"""协同脚本的数据目录。目录优先级须与 Swift 的 CollabPaths 保持一致。"""

import os
from pathlib import Path


def data_directory():
    override = os.environ.get("COLLAB_DATA_DIR")
    if override:
        return Path(os.path.abspath(override))
    home = Path.home()
    standard = home / "Library/Application Support/CollabIsland/data"
    legacy = home / "ai-collab/viz/data"
    return legacy if not standard.exists() and legacy.is_dir() else standard


if __name__ == "__main__":
    print(data_directory())
