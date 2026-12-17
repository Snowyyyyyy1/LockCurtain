#!/bin/bash
# 将 InsightFace 人脸特征模型（ONNX）转换并编译为 Models/FaceEmbedder_<模型>.mlmodelc
#
# 用法:
#   ./scripts/fetch-face-model.sh [--model mbf|r50] [--force]
#     mbf（默认）: buffalo_sc 的 w600k_mbf，MobileFaceNet，6.6MB，最省电
#     r50        : buffalo_l 的 w600k_r50，ResNet-50，约 83MB（FP16）；仅供离线对比。
#                  2026-12-17 在主人实拍与人为降质样本上未优于 mbf，推理慢约 4 倍，app 未采用
#   已存在对应 .mlmodelc 时跳过，--force 强制重建
#   mbf 编译完会装到 ~/Library/Application Support/LockCurtain/Models/：发布包不带模型，App 从那里读
#
# 模型来源与许可:
#   - 项目: deepinsight/insightface v0.7 release（buffalo_sc.zip / buffalo_l.zip）
#   - 输入 112x112 RGB [-1, 1]（ArcFace 五点对齐），输出 512 维向量
#   - 许可: 非商用研究与个人自用（InsightFace Pre-trained Models: non-commercial research only）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

FORCE=0
VARIANT=mbf
while [ $# -gt 0 ]; do
  case "$1" in
    --force) FORCE=1 ;;
    --model) VARIANT="${2:?--model 需要 mbf 或 r50}"; shift ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
  shift
done

case "$VARIANT" in
  mbf)
    PACK="buffalo_sc"; ONNX_NAME="w600k_mbf.onnx"
    ZIP_SHA256="57d31b56b6ffa911c8a73cfc1707c73cab76efe7f13b675a05223bf42de47c72"
    ONNX_SHA256="9cc6e4a75f0e2bf0b1aed94578f144d15175f357bdc05e815e5c4a02b319eb4f"
    ARCH="MobileFaceNet (w600k_mbf)"; MIN_COS=0.999 ;;
  r50)
    PACK="buffalo_l"; ONNX_NAME="w600k_r50.onnx"
    ZIP_SHA256="80ffe37d8a5940d59a7384c201a2a38d4741f2f3c51eef46ebb28218a7b0ca2f"
    ONNX_SHA256="4c06341c33c2ca1f86781dab0e829f88ad5b64be9fba56e56bc9ebdefc619e43"
    # ResNet-50 层深，FP16 误差逐层累积：随机噪声输入上实测 0.9985。分数偏差约 0.0015，相对 0.42 阈值可忽略
    ARCH="ResNet-50 (w600k_r50)"; MIN_COS=0.998 ;;
  *) echo "未知模型: $VARIANT（可选 mbf / r50）" >&2; exit 2 ;;
esac

MODEL_NAME="FaceEmbedder_${ONNX_NAME%.onnx}"
OUT_DIR="$ROOT/Models"
OUT_MLMODELC="$OUT_DIR/$MODEL_NAME.mlmodelc"

ZIP_URL="https://github.com/deepinsight/insightface/releases/download/v0.7/$PACK.zip"

CACHE_DIR="$ROOT/.cache/face-models"
VENV_DIR="${COREML_VENV:-$ROOT/.cache/coreml-venv}"
ZIP_FILE="$CACHE_DIR/$PACK.zip"
ONNX_FILE="$CACHE_DIR/$PACK/$ONNX_NAME"
MLPACKAGE="$CACHE_DIR/$MODEL_NAME.mlpackage"

# 装到用户模型目录：发布包不带模型，App 从这里读（见 VisionGuardAdapter.userModelURL）。
# r50 只供离线对比，App 不用，不装
INSTALL_DIR="$HOME/Library/Application Support/LockCurtain/Models"
install_for_app() {
  [ "$VARIANT" = mbf ] || return 0
  mkdir -p "$INSTALL_DIR"
  rm -rf "$INSTALL_DIR/$MODEL_NAME.mlmodelc"
  ditto "$OUT_MLMODELC" "$INSTALL_DIR/$MODEL_NAME.mlmodelc"
  echo "已装到: $INSTALL_DIR/$MODEL_NAME.mlmodelc（重新开启视觉防偷窥即可，不用重启 App）"
}

if [ "$FORCE" -eq 0 ] && [ -d "$OUT_MLMODELC" ]; then
  echo "[fetch-face-model] 已存在: ${OUT_MLMODELC}（使用 --force 强制重建）"
  install_for_app
  exit 0
fi

mkdir -p "$CACHE_DIR" "$OUT_DIR"

# ------------------------------------------------------------------------------
# 1. 下载并校验 buffalo_sc.zip 与 w600k_mbf.onnx
# ------------------------------------------------------------------------------
echo "[1/4] 获取并校验 $ONNX_NAME"
if [ ! -f "$ZIP_FILE" ]; then
  # 先下到 .part 再改名：下载中断不会留下半截文件让以后每次都校验失败
  curl -fSL --retry 3 -o "$ZIP_FILE.part" "$ZIP_URL"
  mv "$ZIP_FILE.part" "$ZIP_FILE"
fi
echo "$ZIP_SHA256  $ZIP_FILE" | shasum -a 256 -c - >/dev/null

if [ ! -f "$ONNX_FILE" ]; then
  unzip -oq "$ZIP_FILE" "$ONNX_NAME" -d "$CACHE_DIR/$PACK"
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
"$VENV_DIR/bin/python" - "$ONNX_FILE" "$MLPACKAGE" "$ARCH" "$PACK" "$MIN_COS" <<'PY'
import sys
import numpy as np
import torch
import onnxruntime as ort
from onnx2torch import convert
import coremltools as ct
from PIL import Image

onnx_path, out_pkg, arch, pack = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
min_cos = float(sys.argv[5])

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
mlmodel.short_description = f"InsightFace {arch} 512-d face embedding model for Apple Silicon ANE"
mlmodel.author = f"Converted from deepinsight/insightface v0.7 {pack}"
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
if cos < min_cos:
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
install_for_app
