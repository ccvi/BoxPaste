from .store import DSStore, DSStoreEntry

# 原版是 version("ds_store")，靠已安装的 distribution 元数据。
# vendored 进 Tools/_vendor 之后没有 dist-info，那个调用会抛
# PackageNotFoundError，所以钉成常量。
__version__ = "1.3.4"

__all__ = ["DSStore", "DSStoreEntry", "__version__"]
