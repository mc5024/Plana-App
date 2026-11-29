#!/usr/bin/env python3
"""把本地超分的三家模型转成 iOS 用的 Core ML 包(assets/models/upscale/*.mlpackage)。

源权重(都是原作者发布的那一份,许可证见 THIRD_PARTY_NOTICES.md):
  waifu2x CUNet(nagadomi/nunif,MIT)
    https://github.com/nagadomi/nunif/releases/download/0.0.0/waifu2x_pretrained_models_20250502.zip
    取 pretrained_models/cunet/art/noise0_scale2x.pth
  Real-CUGAN v3(bilibili/ailab,MIT)
    up2x-latest-conservative.pth / up4x-latest-conservative.pth
    官方 README 里的网盘 / Release;HF 上 spaces/mayhug/Real-CUGAN 的 weights/ 是同一份
    (sha256 6cfe3b23… / a8c8185d…)
  Real-ESRGAN(xinntao/Real-ESRGAN,BSD-3-Clause)
    https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.2.4/RealESRGAN_x4plus_anime_6B.pth

网络结构在 upscale_nets.py(照上游逐层抄的独立实现,不依赖 basicsr / nunif,
权重键名一致、strict 加载)。每个网络都包成「同尺寸语义」:
  input  : float32 [1, 3, T, T],RGB 0..1
  output : float32 [1, 3, sT, sT],RGB 0..1(已夹到 0..1)
网络自己要的边(waifu2x / Real-CUGAN 的 offset)在模型里用 reflect 补。整图按
T×T 切块跑,每块四周 context 像素是借邻块的上下文、出图时丢掉 —— 原生侧
(tool/ios/SceneDelegate.swift 的 UpscaleModelBridge)从模型元数据里读 scale /
tile / context,不在 Swift 里写死。

权重存 FP16:实测 8 位量化在 Real-ESRGAN 上 PSNR 只剩 42dB、个别像素差到 51/255,
超分就是要那点细节,不省这几 MB。

用法(需要 torch、coremltools;转换在任何平台都能做,核对推理要 macOS):
  python tool/coreml/convert_upscale.py <权重目录> assets/models/upscale [--tile 512]
"""

import argparse
import os
import shutil
import sys

import numpy as np
import torch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import upscale_nets as N  # noqa: E402

# id → (网络名, 倍率, 上下文像素, 说明, 许可证)
MODELS = {
    "waifu2x_cunet_2x": ("waifu2x_noise0", 2, 24,
                         "waifu2x CUNet art noise0 2x (nagadomi/nunif)", "MIT"),
    "realcugan_2x": ("cugan2x_conservative", 2, 24,
                     "Real-CUGAN v3 up2x conservative (bilibili/ailab)", "MIT"),
    "realcugan_4x": ("cugan4x_conservative", 4, 24,
                     "Real-CUGAN v3 up4x conservative (bilibili/ailab)", "MIT"),
    # RRDB 的感受野大,块边上下文给少了会在接缝处留印子(实测 16 不够、32 够)
    "realesrgan_anime_4x": ("esrgan_anime6b", 4, 32,
                            "Real-ESRGAN x4plus anime 6B (xinntao/Real-ESRGAN)", "BSD-3-Clause"),
}


def convert(model_id, wdir, out_dir, tile):
    import coremltools as ct

    net_name, scale, context, desc, lic = MODELS[model_id]
    net = N.load(net_name, wdir)
    assert net.scale == scale
    x = torch.rand(1, 3, tile, tile)
    with torch.no_grad():
        ref = net(x)
        traced = torch.jit.trace(net, x)
    assert tuple(ref.shape) == (1, 3, tile * scale, tile * scale), ref.shape

    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS16,
        inputs=[ct.TensorType(name="input", shape=(1, 3, tile, tile), dtype=np.float32)],
        outputs=[ct.TensorType(name="output", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT16,
    )
    ml.short_description = f"Plana 本地超分:{desc}"
    ml.license = lic
    ml.version = "1"
    meta = ml.user_defined_metadata
    meta["plana.scale"] = str(scale)
    meta["plana.tile"] = str(tile)
    meta["plana.context"] = str(context)
    path = os.path.join(out_dir, f"{model_id}.mlpackage")
    shutil.rmtree(path, ignore_errors=True)
    ml.save(path)
    size = sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(path) for f in fs)
    print(f"{model_id}: {path} ({size / 1e6:.1f} MB)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("weights")
    ap.add_argument("out")
    ap.add_argument("--tile", type=int, default=512)
    ap.add_argument("--only", nargs="*")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    for mid in a.only or MODELS:
        convert(mid, a.weights, a.out, a.tile)


if __name__ == "__main__":
    main()
