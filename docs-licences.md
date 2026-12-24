# Model licences (read 2026-12-23)

Checked against the upstream repository's own metadata and licence file, at the commit named. A model is marked
`redistributable: yes` in `data/catalog.json` only after its row here says **file read**, and the artifact ships the
licence text (and any NOTICE) beside the weights. Re-check when a model's commit changes.

| Catalog id | Upstream repo | Commit read | Licence | Evidence | Status |
|---|---|---|---|---|---|
| gemma-4-12b | google/gemma-4-12B-it (and the `-qat-q4_0-gguf` build) | 43c9d014b231 / 29d097773436 | Apache-2.0 | card metadata; the licence page the card links (ai.google.dev/gemma/docs/gemma_4_license, titled "Apache License 2.0") read 2026-12-23: Apache License 2.0 text, so redistribution with notice is allowed; no LICENSE file in the repo (the artifact ships the canonical Apache text) | **file read** (Google's licence page) |
| qwen3-8b | Qwen/Qwen3-8B | b968826d9c46 | Apache-2.0 | `LICENSE` read: Apache License 2.0 text | **file read** |
| devstral-small-2 | mistralai/Devstral-Small-2-24B-Instruct-2512 | d9ff3a2e073c | Apache-2.0 | card says "licensed under the Apache 2.0 License" and links apache.org's text; the GGUF repo's metadata says apache-2.0; no LICENSE file in either repo (the artifact ships the canonical Apache text). The 123B Devstral 2 is different (modified MIT, revenue cap): never mirror it | card text (Apache 2.0 is unmodified, so redistribution is allowed) |
| qwen2.5-coder-1.5b | Qwen/Qwen2.5-Coder-1.5B | read 2026-12-23 | Apache-2.0 | `LICENSE` read: Apache License 2.0 text. The 3B size is under the Qwen research licence: never mirror it | **file read** |
| qwen2.5-coder-7b | Qwen/Qwen2.5-Coder-7B | read 2026-12-23 | Apache-2.0 | `LICENSE` read: Apache License 2.0 text | **file read** |
| flux2-klein-4b | black-forest-labs/FLUX.2-klein-4B | e7b7dc27f91d | Apache-2.0 | `LICENSE.md` read: Apache License 2.0 text. The 9B and dev variants are non-commercial: never mirror them | **file read** |
| z-image-turbo | Tongyi-MAI/Z-Image-Turbo | f332072aa78b | Apache-2.0 | card metadata, and the project's GitHub repo (Tongyi-MAI/Z-Image) `LICENSE` read on 2026-12-23: Apache License 2.0 text; the weights repo has no LICENSE file | **file read** (code repo) |
| wan-2.2-ti2v-5b | Wan-AI/Wan2.2-TI2V-5B | 921dbaf3f167 | Apache-2.0 | card text "licensed under the Apache 2.0 License" and a pointer to LICENSE.txt, which is not in the weights repo; the GitHub repo Wan-Video/Wan2.2 `LICENSE.txt` read on 2026-12-23: Apache License 2.0 text | **file read** (code repo) |
| ace-step-1.5-turbo | ACE-Music/Ace-Step1.5 (GitHub ACE-Music/ACE-Step-1.5) | 19671f406d60 | MIT | card metadata; the GitHub repo has an MIT LICENSE; the weights repo has no LICENSE file; the turbo checkpoint lives in `acestep-v15-turbo`, whose repo metadata could not be read | metadata only, turbo repo unverified |
| qwen3-4b-npu | Qwen/Qwen3-4B (LICENSE read, sha-pinned in the mirror) | Apache-2.0 | FluidInference/qwen3-4b-int4-ov-npu (Apache-2.0 card) | OpenVINO INT4 build for the NPU, mirrored as is | mirrored |
| qwen3.5-9b | Qwen/Qwen3.5-9B (GGUF from unsloth/Qwen3.5-9B-GGUF) | c20223623576 / 3885219b6810 | Apache-2.0 | `LICENSE` read 2026-12-24: Apache License 2.0 text; the GGUF repo's metadata says apache-2.0 | **file read** |
| qwen3.8-27b | Qwen/Qwen3.8-27B (GGUF from unsloth/Qwen3.8-27B-GGUF) | 37561816e66b / 4af51b3542f7 | Apache-2.0 | `LICENSE` read 2026-12-24: Apache License 2.0 text; the GGUF repo's metadata says apache-2.0 | **file read** |
| qwen4-35b-a3b | Qwen/Qwen4-35B-A3B (GGUF from ggml-org/Qwen4-35B-A3B-GGUF) | c93e56b88723 / 3491e7cd686a | Apache-2.0 | `LICENSE` read 2026-12-24: Apache License 2.0 text; the GGUF repo's metadata says apache-2.0 | **file read** |

Where a repo ships no LICENSE file, the artifact carries the Apache-2.0 / MIT text copied from the licence's canonical
source plus the upstream card, so the notice requirement is met either way.
