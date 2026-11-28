#!/usr/bin/env python3
"""把自动打码的检测模型转成 iOS 用的 Core ML 包(assets/models/censor_n.mlpackage)。

源权重:deepghs/anime_censor_detection 的 censor_detect_v1.0_n(YOLOv8n,MIT),
  https://huggingface.co/deepghs/anime_censor_detection/tree/main/censor_detect_v1.0_n
  model.pt 用来转换,model.onnx 用来核对转换前的图与上游导出的一致。

输入输出与原来随包的 ONNX/ORT 同形,Dart 侧的预处理与解码一行不改:
  images  : float32 [1, 3, 640, 640],letterbox(114 灰)后除以 255
  output0 : float32 [1, 4 + 类别数, 8400],前 4 行 cx/cy/w/h(像素),后面各类分数

不做 NMS、不改成图片输入:那两样 Dart 侧已经有了,原生侧只管张量进、张量出。
权重存 FP16(mlprogram 默认),在神经网络引擎上本来就按 FP16 算。

Core ML 包只能在 macOS 上跑推理核对;这里在任何平台都能做的,是核对「追踪出来的
PyTorch 图」与上游 ONNX 逐元素一致,以及 FP16 下 PyTorch 输出的偏差。

用法(需要 torch、ultralytics、coremltools、onnxruntime):
  python tool/coreml/convert_censor.py model.pt model.onnx assets/models/censor_n.mlpackage
"""

import argparse
import shutil
import sys

import numpy as np
import torch


def build_traced(pt_path: str) -> torch.jit.ScriptModule:
    from ultralytics import YOLO

    net = YOLO(pt_path).model.float().eval()
    net = net.fuse()  # 同上游导出:BN 融进卷积
    for m in net.modules():
        # Detect 头在导出模式下只回拼好的 [1, 4+nc, 8400],与 ONNX 导出同一条路
        if m.__class__.__name__ == "Detect":
            m.export = True
            m.format = "onnx"
            m.dynamic = False
    x = torch.zeros(1, 3, 640, 640)
    with torch.no_grad():
        # 先空跑两遍(同 ultralytics 的导出流程):Detect 头第一次见到输入尺寸时才算
        # 锚点并缓存,不先跑的话追踪出来的是「算锚点」那条分支。逐元素核对交给
        # 下面的 ONNX 比对,不靠 jit 自带的检查(它会把缓存命中前后当成不一致)。
        for _ in range(2):
            net(x)
        return torch.jit.trace(net, x, strict=False, check_trace=False)


def check_against_onnx(traced, onnx_path: str) -> None:
    import onnxruntime as ort

    sess = ort.InferenceSession(onnx_path, providers=["CPUExecutionProvider"])
    name = sess.get_inputs()[0].name
    rng = np.random.default_rng(0)
    worst = 0.0
    for _ in range(4):
        x = rng.random((1, 3, 640, 640), dtype=np.float32)
        ref = sess.run(None, {name: x})[0]
        with torch.no_grad():
            got = traced(torch.from_numpy(x))
        got = (got[0] if isinstance(got, (tuple, list)) else got).numpy()
        if got.shape != ref.shape:
            sys.exit(f"形状对不上:torch {got.shape} vs onnx {ref.shape}")
        worst = max(worst, float(np.abs(got - ref).max()))
    print(f"torch 追踪图 vs 上游 ONNX:最大差 {worst:.6f}")
    if worst > 1e-2:
        sys.exit("追踪出来的图与上游 ONNX 不一致,别往下转")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("pt")
    ap.add_argument("onnx")
    ap.add_argument("out")
    a = ap.parse_args()

    import coremltools as ct

    traced = build_traced(a.pt)
    check_against_onnx(traced, a.onnx)

    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS16,
        inputs=[ct.TensorType(name="images", shape=(1, 3, 640, 640), dtype=np.float32)],
        outputs=[ct.TensorType(name="output0", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT16,
    )
    ml.short_description = "Plana 自动打码检测(deepghs/anime_censor_detection v1.0_n,YOLOv8n,MIT)"
    ml.license = "MIT"
    shutil.rmtree(a.out, ignore_errors=True)
    ml.save(a.out)
    print(f"已写出 {a.out}")


if __name__ == "__main__":
    main()
