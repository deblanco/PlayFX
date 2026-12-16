#!/usr/bin/env python3
"""Converts a Practical-RIFE model (hzwer, MIT) to Core ML: the models the "RIFE" frame-interpolation engine ships
(Models/RIFE, see its README.PlayFX) and the ones `psrp rife` measures (docs/FRAME_INTERPOLATION.md, "RIFE").

A build-time tool: the script doesn't ship, the models it makes do (compiled). It needs torch, coremltools (BSD) and numpy < 2.3 (coremltools 9 casts
one-element arrays to ints, which later numpy refuses), and a model folder from Practical-RIFE's
README ("Trained Model"; code and weights are MIT): its `train_log` with `IFNet_HDv3.py` and `flownet.pkl`. The model
code is imported from there, not copied here; its one missing import, the backward warp, is ours below.

    python convert-rife.py --train-log path/to/train_log --size 1920x1088 --out rife-1920x1088.mlpackage

One fixed size per package (Core ML wants static shapes); width and height must be multiples of 64 / scale (the
coarsest block works at 1/64 of the frame times scale). --scale 0.5 estimates the motion at half size, as
Practical-RIFE's own --scale: about a quarter of the blocks' cost. In: two RGB images (BGRA pixel buffers, 0-255) and the timestep (1x1x1x1, 0-1).
Out: the RGB image at that time.
"""

import argparse
import importlib.util
import sys
import types
from pathlib import Path

import coremltools as ct
import torch
import torch.nn.functional as F


def warp(image: torch.Tensor, flow: torch.Tensor) -> torch.Tensor:
    """Samples `image` where `flow` (pixels, x then y) points from each output pixel, clamping at the edges."""
    _, _, h, w = flow.shape
    xs = torch.linspace(-1.0, 1.0, w).view(1, 1, 1, w).expand(flow.shape[0], 1, h, w)
    ys = torch.linspace(-1.0, 1.0, h).view(1, 1, h, 1).expand(flow.shape[0], 1, h, w)
    grid = torch.cat((xs, ys), 1) + torch.cat((flow[:, 0:1] / ((w - 1) / 2), flow[:, 1:2] / ((h - 1) / 2)), 1)
    return F.grid_sample(image, grid.permute(0, 2, 3, 1), mode="bilinear", padding_mode="border", align_corners=True)


def load_ifnet(train_log: Path) -> torch.nn.Module:
    # IFNet_HDv3.py imports `warp` from the repository's `model.warplayer`: give it ours.
    model_pkg = types.ModuleType("model")
    warplayer = types.ModuleType("model.warplayer")
    warplayer.warp = warp
    model_pkg.warplayer = warplayer
    sys.modules["model"], sys.modules["model.warplayer"] = model_pkg, warplayer
    spec = importlib.util.spec_from_file_location("rife_ifnet", train_log / "IFNet_HDv3.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    net = module.IFNet()
    state = torch.load(train_log / "flownet.pkl", map_location="cpu", weights_only=True)
    state = {k.replace("module.", ""): v for k, v in state.items()}
    missing, unexpected = net.load_state_dict(state, strict=False)
    if missing:
        sys.exit(f"weights missing for: {missing}")
    if unexpected:
        print(f"ignored (training only): {len(unexpected)} tensors")
    return net.eval()


class Middle(torch.nn.Module):
    def __init__(self, net: torch.nn.Module, scale: float):
        super().__init__()
        self.net = net
        self.scale_list = [s / scale for s in (16, 8, 4, 2, 1)]

    def forward(self, img0, img1, timestep):
        _, _, merged = self.net(torch.cat((img0, img1), 1), timestep, scale_list=self.scale_list)
        return (merged[4] * 255.0).clamp(0.0, 255.0)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--train-log", type=Path, required=True)
    parser.add_argument("--size", required=True, help="WxH, multiples of 64 / scale")
    parser.add_argument("--scale", type=float, default=1.0, help="1 (full-size motion) or 0.5 (half)")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    width, height = (int(v) for v in args.size.split("x"))
    step = int(64 / args.scale)
    if width % step or height % step:
        sys.exit(f"width and height must be multiples of {step}")

    model = Middle(load_ifnet(args.train_log), args.scale).eval()
    example = (torch.rand(1, 3, height, width), torch.rand(1, 3, height, width), torch.full((1, 1, 1, 1), 0.5))
    with torch.no_grad():
        traced = torch.jit.trace(model, example)
    image = dict(shape=(1, 3, height, width), scale=1 / 255.0, color_layout=ct.colorlayout.RGB)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="img0", **image), ct.ImageType(name="img1", **image),
                ct.TensorType(name="timestep", shape=(1, 1, 1, 1))],
        outputs=[ct.ImageType(name="middle", color_layout=ct.colorlayout.RGB)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS15,
    )
    mlmodel.short_description = "Practical-RIFE (hzwer, MIT): the image between two, at timestep"
    mlmodel.save(str(args.out))
    print(f"wrote {args.out} ({width}x{height}, scale {args.scale})")


if __name__ == "__main__":
    main()
