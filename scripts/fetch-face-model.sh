#!/bin/bash
# 将 InsightFace buffalo_sc 的 w600k_mbf.onnx 转换并编译为 Models/FaceEmbedder_w600k_mbf.mlmodelc
#
# 用法:
#   ./scripts/fetch-face-model.sh            # 若 Models/FaceEmbedder_w600k_mbf.mlmodelc 已存在则跳过
#   ./scripts/fetch-face-model.sh --force    # 强制重新转换并编译
#
# 模型来源与许可:
#   - 项目: deepinsight/insightface v0.7 (buffalo_sc.zip -> w600k_mbf.onnx)
#   - URL:  https://github.com/deepinsight/insightface/releases/download/v0.7/buffalo_sc.zip
#   - 架构: MobileFaceNet (ArcFace @ WebFace600K), 输入 112x112 RGB [-1, 1], 输出 512 维向量
#   - 许可: 非商用研究与个人自用（InsightFace Pre-trained Models: non-commercial research only）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

FORCE=0
if [ "${1:-}" = "--force" ]; then
  FORCE=1
fi

MODEL_NAME="FaceEmbedder_w600k_mbf"
OUT_DIR="$ROOT/Models"
OUT_MLMODELC="$OUT_DIR/$MODEL_NAME.mlmodelc"

ZIP_URL="https://github.com/deepinsight/insightface/releases/download/v0.7/buffalo_sc.zip"
ZIP_SHA256="57d31b56b6ffa911c8a73cfc1707c73cab76efe7f13b675a05223bf42de47c72"
ONNX_SHA256="9cc6e4a75f0e2bf0b1aed94578f144d15175f357bdc05e815e5c4a02b319eb4f"

CACHE_DIR="$ROOT/.cache/face-models"
VENV_DIR="$ROOT/.cache/coreml-venv"
ZIP_FILE="$CACHE_DIR/buffalo_sc.zip"
ONNX_FILE="$CACHE_DIR/buffalo_sc/w600k_mbf.onnx"
MLPACKAGE="$CACHE_DIR/$MODEL_NAME.mlpackage"

if [ "$FORCE" -eq 0 ] && [ -d "$OUT_MLMODELC" ]; then
  echo "[fetch-face-model] 已存在: ${OUT_MLMODELC}（使用 --force 强制重建）"
  exit 0
fi

mkdir -p "$CACHE_DIR" "$OUT_DIR"

# ------------------------------------------------------------------------------
# 1. 下载并校验 buffalo_sc.zip 与 w600k_mbf.onnx
# ------------------------------------------------------------------------------
echo "[1/4] 获取并校验 w600k_mbf.onnx"
if [ ! -f "$ZIP_FILE" ]; then
  curl -fsSL -o "$ZIP_FILE" "$ZIP_URL"
fi
echo "$ZIP_SHA256  $ZIP_FILE" | shasum -a 256 -c - >/dev/null

if [ ! -f "$ONNX_FILE" ]; then
  unzip -oq "$ZIP_FILE" "w600k_mbf.onnx" -d "$CACHE_DIR/buffalo_sc"
fi
echo "$ONNX_SHA256  $ONNX_FILE" | shasum -a 256 -c - >/dev/null
echo "  SHA256 校验通过: $ONNX_FILE"

# ------------------------------------------------------------------------------
# 2. 准备 Python 3.12 转换环境（缓存于 .cache/coreml-venv）
# ------------------------------------------------------------------------------
echo "[2/4] 检查转换环境 (.cache/coreml-venv)"
if ! command -v uv >/dev/null 2>&1; then
  echo "错误: 未找到 uv，请先安装 uv (https://docs.astral.sh/uv/)" >&2
  exit 1
fi
if [ ! -x "$VENV_DIR/bin/python" ]; then
  uv venv "$VENV_DIR" --python 3.12
  uv pip install --python "$VENV_DIR/bin/python" \
    onnx onnx2torch onnxruntime torch coremltools numpy pillow
fi

# ------------------------------------------------------------------------------
# 3. ONNX -> PyTorch -> CoreML MLProgram (FP16, ImageType RGB [-1, 1]) 并核对精度
# ------------------------------------------------------------------------------
echo "[3/4] 转换 ONNX -> CoreML FP16 ($MLPACKAGE)"
rm -rf "$MLPACKAGE"
"$VENV_DIR/bin/python" - "$ONNX_FILE" "$MLPACKAGE" <<'PY'
import sys
import numpy as np
import torch
import onnxruntime as ort
from onnx2torch import convert
import coremltools as ct
from PIL import Image

onnx_path, out_pkg = sys.argv[1], sys.argv[2]

pt_model = convert(onnx_path)
pt_model.eval()

class FaceEmbeddingWrapper(torch.nn.Module):
    def __init__(self, backbone):
        super().__init__()
        self.backbone = backbone

    def forward(self, x):
        return self.backbone(x)

wrapper = FaceEmbeddingWrapper(pt_model).eval()
example = torch.randn(1, 3, 112, 112)
with torch.no_grad():
    traced = torch.jit.trace(wrapper, example)

mlmodel = ct.convert(
    traced,
    inputs=[
        ct.ImageType(
            name="face_image",
            shape=(1, 3, 112, 112),
            scale=1.0 / 127.5,
            bias=[-1.0, -1.0, -1.0],
            color_layout=ct.colorlayout.RGB,
        )
    ],
    outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
    compute_precision=ct.precision.FLOAT16,
    minimum_deployment_target=ct.target.macOS14,
    convert_to="mlprogram",
)
mlmodel.short_description = (
    "InsightFace MobileFaceNet (w600k_mbf) 512-d face embedding model for Apple Silicon ANE"
)
mlmodel.author = "Converted from deepinsight/insightface v0.7 buffalo_sc (w600k_mbf.onnx)"
mlmodel.license = "Non-commercial research purposes only (InsightFace / WebFace600K)"
mlmodel.save(out_pkg)

# 数值一致性回归校验（CoreML FP16 vs ONNXRuntime FP32）
rng = np.random.default_rng(42)
img_u8 = rng.integers(0, 256, size=(112, 112, 3), dtype=np.uint8)
pil_img = Image.fromarray(img_u8, mode="RGB")

ort_in = ((img_u8.astype(np.float32) - 127.5) / 127.5).transpose(2, 0, 1)[None, ...]
sess = ort.InferenceSession(onnx_path, providers=["CPUExecutionProvider"])
ort_emb = sess.run(None, {sess.get_inputs()[0].name: ort_in})[0].reshape(-1)
ort_norm = ort_emb / np.linalg.norm(ort_emb)

cm_out = mlmodel.predict({"face_image": pil_img})["embedding"].reshape(-1)
cm_norm = cm_out / np.linalg.norm(cm_out)

cos = float(np.dot(ort_norm, cm_norm))
max_diff = float(np.max(np.abs(ort_norm - cm_norm)))
print(f"  数值一致性校验: dim={cm_out.shape[0]}, cosine={cos:.6f}, max_abs_diff={max_diff:.6f}")
if cos < 0.999:
    raise SystemExit(f"错误: CoreML 转换精度漂移过大 (cosine={cos:.6f})")
PY

# ------------------------------------------------------------------------------
# 4. 使用本机 xcrun coremlc 编译为 .mlmodelc
# ------------------------------------------------------------------------------
echo "[4/4] 编译为 .mlmodelc ($OUT_MLMODELC)"
rm -rf "$OUT_MLMODELC"
xcrun coremlc compile "$MLPACKAGE" "$OUT_DIR" >/dev/null
du -sh "$OUT_MLMODELC"
echo "完成: $OUT_MLMODELC"
