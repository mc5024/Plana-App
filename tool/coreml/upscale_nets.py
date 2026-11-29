"""三个超分网络的独立实现(不依赖 basicsr / nunif),权重键名与上游一致。

每个网络都包成「同尺寸语义」:输入 [1,3,T,T] RGB 0..1,输出 [1,3,sT,sT] RGB 0..1。
网络自己需要的边缘(waifu2x / Real-CUGAN 的 offset)在模型里用 reflect 补,
拼块时外面再多给一圈上下文,块边那几像素丢掉不用。
"""
import torch
import torch.nn as nn
import torch.nn.functional as F


def crop(x, n):
    return x[:, :, n:-n, n:-n]


# ---------------- CUNet(waifu2x cunet / Real-CUGAN 同一套骨架) ----------------

class SEBlock(nn.Module):
    def __init__(self, c, reduction=8, bias=True):
        super().__init__()
        self.conv1 = nn.Conv2d(c, c // reduction, 1, 1, 0, bias=bias)
        self.conv2 = nn.Conv2d(c // reduction, c, 1, 1, 0, bias=bias)

    def forward(self, x):
        z = torch.mean(x, dim=(2, 3), keepdim=True)
        z = torch.sigmoid(self.conv2(F.relu(self.conv1(z))))
        return x * z


class UNetConv(nn.Module):
    def __init__(self, cin, cmid, cout, se):
        super().__init__()
        self.conv = nn.Sequential(
            nn.Conv2d(cin, cmid, 3, 1, 0), nn.LeakyReLU(0.1),
            nn.Conv2d(cmid, cout, 3, 1, 0), nn.LeakyReLU(0.1),
        )
        self.seblock = SEBlock(cout) if se else None

    def forward(self, x):
        z = self.conv(x)
        return self.seblock(z) if self.seblock is not None else z


class UNet1(nn.Module):
    def __init__(self, cin, cout, deconv, x3=False):
        super().__init__()
        self.conv1 = UNetConv(cin, 32, 64, se=False)
        self.conv1_down = nn.Conv2d(64, 64, 2, 2, 0)
        self.conv2 = UNetConv(64, 128, 64, se=True)
        self.conv2_up = nn.ConvTranspose2d(64, 64, 2, 2, 0)
        self.conv3 = nn.Conv2d(64, 64, 3, 1, 0)
        if deconv:
            self.conv_bottom = (nn.ConvTranspose2d(64, cout, 5, 3, 2) if x3
                                else nn.ConvTranspose2d(64, cout, 4, 2, 3))
        else:
            self.conv_bottom = nn.Conv2d(64, cout, 3, 1, 0)

    def forward(self, x):
        x1 = self.conv1(x)
        x2 = F.leaky_relu(self.conv1_down(x1), 0.1)
        x2 = self.conv2(x2)
        x2 = F.leaky_relu(self.conv2_up(x2), 0.1)
        x3 = F.leaky_relu(self.conv3(crop(x1, 4) + x2), 0.1)
        return self.conv_bottom(x3)


class UNet2(nn.Module):
    def __init__(self, cin, cout, deconv):
        super().__init__()
        self.conv1 = UNetConv(cin, 32, 64, se=False)
        self.conv1_down = nn.Conv2d(64, 64, 2, 2, 0)
        self.conv2 = UNetConv(64, 64, 128, se=True)
        self.conv2_down = nn.Conv2d(128, 128, 2, 2, 0)
        self.conv3 = UNetConv(128, 256, 128, se=True)
        self.conv3_up = nn.ConvTranspose2d(128, 128, 2, 2, 0)
        self.conv4 = UNetConv(128, 64, 64, se=True)
        self.conv4_up = nn.ConvTranspose2d(64, 64, 2, 2, 0)
        self.conv5 = nn.Conv2d(64, 64, 3, 1, 0)
        self.conv_bottom = (nn.ConvTranspose2d(64, cout, 4, 2, 3) if deconv
                            else nn.Conv2d(64, cout, 3, 1, 0))

    def forward(self, x):
        x1 = self.conv1(x)
        x2 = F.leaky_relu(self.conv1_down(x1), 0.1)
        x2 = self.conv2(x2)
        x3 = F.leaky_relu(self.conv2_down(x2), 0.1)
        x3 = self.conv3(x3)
        x3 = F.leaky_relu(self.conv3_up(x3), 0.1)
        x4 = self.conv4(crop(x2, 4) + x3)
        x4 = F.leaky_relu(self.conv4_up(x4), 0.1)
        x5 = F.leaky_relu(self.conv5(crop(x1, 16) + x4), 0.1)
        return self.conv_bottom(x5)


class Waifu2xCUNet2x(nn.Module):
    """nunif waifu2x.upcunet(cunet/art/*_scale2x)。offset 36(输出侧)= 输入侧补 18。"""
    scale = 2
    pad = 18

    def __init__(self, no_clip=True):
        super().__init__()
        self.unet1 = UNet1(3, 3, deconv=True)
        self.unet2 = UNet2(3, 3, deconv=False)
        self.no_clip = no_clip

    def forward(self, x):
        x = F.pad(x, (self.pad,) * 4, mode="reflect")
        z1 = self.unet1(x)
        if not self.no_clip:  # 只有很老的权重是 False
            z1 = torch.clamp(z1, 0.0, 1.0)
        z2 = self.unet2(z1)
        return torch.clamp(crop(z1, 20) + z2, 0.0, 1.0)


class RealCUGAN(nn.Module):
    """bilibili Real-CUGAN v3(weights_v3,非 pro),等价于官方 tile_mode=0 那条路。"""

    def __init__(self, scale):
        super().__init__()
        self.scale = scale
        if scale == 2:
            self.unet1 = UNet1(3, 3, deconv=True)
            self.unet2 = UNet2(3, 3, deconv=False)
            self.pad = 18
        elif scale == 3:
            self.unet1 = UNet1(3, 3, deconv=True, x3=True)
            self.unet2 = UNet2(3, 3, deconv=False)
            self.pad = 14
        elif scale == 4:
            self.unet1 = UNet1(3, 64, deconv=True)
            self.unet2 = UNet2(64, 64, deconv=False)
            self.ps = nn.PixelShuffle(2)
            self.conv_final = nn.Conv2d(64, 12, 3, 1, padding=0, bias=True)
            self.pad = 19
        else:
            raise ValueError(scale)

    def forward(self, x):
        x00 = x
        x = F.pad(x, (self.pad,) * 4, mode="reflect")
        x = self.unet1(x)
        x0 = self.unet2(x)
        x = crop(x, 20) + x0
        if self.scale == 4:
            x = crop(self.conv_final(x), 1)
            x = self.ps(x)
            x = x + F.interpolate(x00, scale_factor=4.0, mode="nearest")
        return torch.clamp(x, 0.0, 1.0)


# ---------------- Real-ESRGAN ----------------

class ResidualDenseBlock(nn.Module):
    def __init__(self, nf=64, gc=32):
        super().__init__()
        self.conv1 = nn.Conv2d(nf, gc, 3, 1, 1)
        self.conv2 = nn.Conv2d(nf + gc, gc, 3, 1, 1)
        self.conv3 = nn.Conv2d(nf + 2 * gc, gc, 3, 1, 1)
        self.conv4 = nn.Conv2d(nf + 3 * gc, gc, 3, 1, 1)
        self.conv5 = nn.Conv2d(nf + 4 * gc, nf, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(0.2)

    def forward(self, x):
        x1 = self.lrelu(self.conv1(x))
        x2 = self.lrelu(self.conv2(torch.cat((x, x1), 1)))
        x3 = self.lrelu(self.conv3(torch.cat((x, x1, x2), 1)))
        x4 = self.lrelu(self.conv4(torch.cat((x, x1, x2, x3), 1)))
        x5 = self.conv5(torch.cat((x, x1, x2, x3, x4), 1))
        return x5 * 0.2 + x


class RRDB(nn.Module):
    def __init__(self, nf, gc=32):
        super().__init__()
        self.rdb1 = ResidualDenseBlock(nf, gc)
        self.rdb2 = ResidualDenseBlock(nf, gc)
        self.rdb3 = ResidualDenseBlock(nf, gc)

    def forward(self, x):
        return self.rdb3(self.rdb2(self.rdb1(x))) * 0.2 + x


class RRDBNet4x(nn.Module):
    """RealESRGAN_x4plus_anime_6B:num_block=6,num_feat=64,num_grow_ch=32,scale=4。"""
    scale = 4
    pad = 0

    def __init__(self, num_block=6, nf=64, gc=32):
        super().__init__()
        self.conv_first = nn.Conv2d(3, nf, 3, 1, 1)
        self.body = nn.Sequential(*[RRDB(nf, gc) for _ in range(num_block)])
        self.conv_body = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_up1 = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_up2 = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_hr = nn.Conv2d(nf, nf, 3, 1, 1)
        self.conv_last = nn.Conv2d(nf, 3, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(0.2)

    def forward(self, x):
        feat = self.conv_first(x)
        feat = feat + self.conv_body(self.body(feat))
        feat = self.lrelu(self.conv_up1(F.interpolate(feat, scale_factor=2.0, mode="nearest")))
        feat = self.lrelu(self.conv_up2(F.interpolate(feat, scale_factor=2.0, mode="nearest")))
        return torch.clamp(self.conv_last(self.lrelu(self.conv_hr(feat))), 0.0, 1.0)


class SRVGGNetCompact4x(nn.Module):
    """realesr-animevideov3:num_feat=64,num_conv=16,upscale=4,PReLU。"""
    scale = 4
    pad = 0

    def __init__(self, nf=64, num_conv=16):
        super().__init__()
        body = [nn.Conv2d(3, nf, 3, 1, 1), nn.PReLU(nf)]
        for _ in range(num_conv):
            body += [nn.Conv2d(nf, nf, 3, 1, 1), nn.PReLU(nf)]
        body.append(nn.Conv2d(nf, 3 * 16, 3, 1, 1))
        self.body = nn.ModuleList(body)
        self.upsampler = nn.PixelShuffle(4)

    def forward(self, x):
        out = x
        for layer in self.body:
            out = layer(out)
        out = self.upsampler(out) + F.interpolate(x, scale_factor=4.0, mode="nearest")
        return torch.clamp(out, 0.0, 1.0)


def _sd(path, key=None):
    c = torch.load(path, map_location="cpu", weights_only=True)
    if key:
        c = c[key]
    return c


def load(name, wdir):
    """name → (eval 模式的网络)。"""
    if name.startswith("waifu2x_"):
        noise = name.split("_")[1]  # waifu2x_noise0 / waifu2x_scale
        fn = "scale2x.pth" if noise == "scale" else f"{noise}_scale2x.pth"
        ck = _sd(f"{wdir}/pretrained_models/cunet/art/{fn}")
        assert ck["name"] == "waifu2x.upcunet", ck["name"]
        net = Waifu2xCUNet2x(no_clip=ck["kwargs"].get("no_clip", False))
        net.load_state_dict(ck["state_dict"], strict=True)
    elif name.startswith("cugan"):
        # cugan2x_conservative / cugan4x_conservative / cugan2x_denoise3x
        sc, variant = name[5:].split("_", 1)
        s = int(sc[0])
        net = RealCUGAN(s)
        sd = _sd(f"{wdir}/up{s}x-latest-{variant}.pth")
        assert "pro" not in sd
        net.load_state_dict(sd, strict=True)
    elif name == "esrgan_anime6b":
        net = RRDBNet4x()
        net.load_state_dict(_sd(f"{wdir}/RealESRGAN_x4plus_anime_6B.pth", "params_ema"), strict=True)
    elif name == "esrgan_animevideov3":
        net = SRVGGNetCompact4x()
        net.load_state_dict(_sd(f"{wdir}/realesr-animevideov3.pth", "params"), strict=True)
    else:
        raise ValueError(name)
    return net.eval()
