# Managed Python runtime locks

Archive Processor bundles these locks for arm64 CPython 3.12.13. The command at the top of each lock regenerates it from the matching `.in` file using uv 0.11.21 and the public PyPI index. Keep the dependency cutoff when regenerating the same runtime. Choose a new cutoff deliberately when updating the runtime. Run each command from this directory.

The installer requires hashes and accepts wheels only. The compact MLX lock also covers Docling setup for a shared compact environment. On macOS 14 that runtime uses
`mlx-compact-macos14.lock`, compiled from the same `mlx-compact.in` with the compatible MLX and OpenCV wheels.
Indra's existing pinned OpenCV dependency requires macOS 15. llama.cpp uses the project's separately pinned native archive and has no PyPI lock.

Use a clean scratch venv when verifying an update. Run `uv pip install --require-hashes --only-binary :all: -r <runtime>.lock` against the venv and check the installed dependencies with `uv pip check`. Installed runtime readiness markers predate these locks and describe installation state. A package already present in a runtime has no new wheel verification until it is installed again.
