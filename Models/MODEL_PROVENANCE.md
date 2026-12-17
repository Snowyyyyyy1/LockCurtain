# Face Embedding Model Provenance

> [PROTOCOL]: Update this header on change, then check GEMINI.md

## 选型结论

第一阶段（个人自用 / 非商用开源）选用 **InsightFace MobileFaceNet (`w600k_mbf`)**，通过 `scripts/fetch-face-model.sh` 转换为 CoreML MLProgram FP16 并编译为 `Models/FaceEmbedder_w600k_mbf.mlmodelc`。

### 候选对比

| 模型 | 来源 | 原始尺寸 (FP32) | CoreML FP16 尺寸 | 向量维度 | 官方基准精度 | 选型定位 |
| --- | --- | --- | --- | --- | --- | --- |
| **MobileFaceNet (`w600k_mbf`)** | `deepinsight/insightface` v0.7 `buffalo_sc` | 13 MB | **6.6 MB** | 512 | LFW 99.70% / CFP-FP 98.00% / AgeDB-30 96.58% / IJB-C@1e-4 95.02% | **默认首选**：极低内存与磁盘占用，适配菜单栏常驻 App，Apple Silicon ANE 单帧亚毫秒级 |
| AdaFace IR-50 (`cvlface_adaface_ir50_webface4m`) | HuggingFace `minchul/cvlface_adaface_ir50_webface4m` | 174.6 MB | ~87 MB | 512 | WebFace4M 高鲁棒性（低质/模糊图更优） | 可选增强项：`FaceEmbedder.swift` 已按维度自适应解耦，后续需要时可直接替换 `.mlmodelc` 无需改 Swift 代码 |

## 原始权重溯源与校验

- **原始归档 URL**: `https://github.com/deepinsight/insightface/releases/download/v0.7/buffalo_sc.zip`
- **归档 SHA256 (`buffalo_sc.zip`)**: `57d31b56b6ffa911c8a73cfc1707c73cab76efe7f13b675a05223bf42de47c72`
- **权重文件**: `w600k_mbf.onnx` (13 MB)
- **权重 SHA256 (`w600k_mbf.onnx`)**: `9cc6e4a75f0e2bf0b1aed94578f144d15175f357bdc05e815e5c4a02b319eb4f`
- **输入规格**: `face_image` — CoreML `ImageType`, 112×112 RGB, 内置归一化 `(x - 127.5) / 127.5` (`scale = 1/127.5, bias = [-1, -1, -1]`)
- **输出规格**: `embedding` — Float32 `[1, 512]`（推理后在 Swift 侧用 `vDSP` 执行 L2 归一化）
- **FP32 vs CoreML FP16 转换精度校验**: 余弦相似度 `0.999973`，归一化向量最大绝对误差 `0.001002`

## Apple M4 Pro ANE 实测基准（2026-12-17）

- **测试设备**: Apple M4 Pro (48 GB Unified Memory, macOS arm64, `computeUnits = .all`)
- **模型体积**: `FaceEmbedder_w600k_mbf.mlmodelc` 仅 **6.6 MB**
- **模型加载耗时**: 热缓存 **38.54 ms**
- **物理内存增量 (`phys_footprint`)**: 纯 CoreML 路径 `1.8 MB -> 7.6 MB (加载) -> 19.1 MB (220 次推理后)`，净增量 **+17.3 MB**（叠加 Vision 检测/关键点/质量管线全量运行总占用约 135 MB）
- **单张 112×112 推理延迟 (200 iters, 20 warmup)**:
  - 纯 ANE 合成帧: `min=0.465 ms | p50=0.523 ms | mean=0.555 ms | p95=0.740 ms | p99=0.792 ms`
  - 真实对齐人脸帧: `min=0.455 ms | p50=0.486 ms | mean=0.495 ms | p95=0.573 ms | p99=0.646 ms`
  - 端到端单帧（Vision 检测+关键点+质量 + Umeyama 112×112 对齐 + ANE 推理）: `p50=20.55 ms | mean=21.46 ms`（命中 IoU 身份缓存跳过推理时约 `9–12 ms`）
- **输出向量规格**: `512` 维，L2 范数 `1.000000`
- **公开测试集余弦相似度区分度**（来源：`ageitgey/face_recognition` MIT 测试人像）：
  - 同人不同角度（`obama.jpg` yaw +1.8° vs `obama2.jpg` yaw -19.9°）: **`0.7240`**
  - 同人不同角度（`obama.jpg` yaw +1.8° vs `obama3.jpg` yaw +11.1° / pitch -16.3°）: **`0.7254`**
  - 同人跨大偏航角（`obama2.jpg` -19.9° vs `obama3.jpg` +11.1°）: **`0.6913`**
  - 不同人（`obama*` vs `biden.jpg`）: **`-0.0201 ~ +0.0269`**
  - 不同人（`obama*` vs `lin-manuel-miranda.png`）: **`+0.0410 ~ +0.0747`**
  - 不同人（`biden.jpg` vs `lin-manuel-miranda.png`）: **`-0.0964`**
  - 正负样本安全间隔: **`0.6166`**（推荐默认阈值 `0.42`）

## 许可证说明

- InsightFace 代码为 MIT License；其预训练模型权重（含 WebFace600K 训练的 `w600k_mbf.onnx`）依据 `deepinsight/insightface/model_zoo/README.md` 声明为 **non-commercial research purposes only（仅限非商用研究与个人自用）**。
- `LockCurtain` 仓库不提交二进制权重文件（已由 `.gitignore` 忽略），通过 `scripts/fetch-face-model.sh` 现场拉取并编译。
- 未来若计划商业分发，可替换为允许商用的自训/开源权重，接口层零改动。
