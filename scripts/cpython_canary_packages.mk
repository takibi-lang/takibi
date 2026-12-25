# The Alpine v3.24 packages of the CPython canary (GitHub issue #2367), pinned as
# the Makefile pins its own. scripts/cpython_canary_image.py reads this file, and
# scripts/fixture_sources.py --pins reads the same form (#1533).
#
# The set is the dependency closure of python3 and py3-pip, with the two packages
# that hold the compiled files, read from the v3.24 main index on 2026-12-23.
# ncurses-terminfo-base, readline and libncursesw serve the interactive prompt.
CPYTHON_LIBBZ2_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/libbz2-1.0.8-r6.apk
CPYTHON_LIBBZ2_SHA256 := 28cb76bb6d11d2a55c3061b5fcb2ab84996412a248b2c9fe52bb710d0a2a84e7
CPYTHON_LIBCRYPTO3_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/libcrypto3-3.5.10-r0.apk
CPYTHON_LIBCRYPTO3_SHA256 := 98038bb712e8e3e9c89e892760c509c4ae2f48a8052d5a5d10973b69c0379ee2
CPYTHON_LIBEXPAT_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/libexpat-2.11.0-r0.apk
CPYTHON_LIBEXPAT_SHA256 := cf19455af9c5c9dcd3915294d299f743553855519431bba38577b8c4a23c4373
CPYTHON_LIBFFI_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/libffi-3.8.3-r0.apk
CPYTHON_LIBFFI_SHA256 := 14553e261afcc113fef929b8bc18daa00b6e3291feec774e8503843068ebe3fd
CPYTHON_LIBGCC_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/libgcc-15.2.0-r5.apk
CPYTHON_LIBGCC_SHA256 := 369aaa6e9d099a737bad6dd3e6c2fe7bb1547ca26d22b94ee0411228f709b403
CPYTHON_LIBNCURSESW_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/libncursesw-6.6_p20260516-r0.apk
CPYTHON_LIBNCURSESW_SHA256 := 51a7aa4b3ec40b144d0801c0544e0a9f62e2a41d04b6067bb5e95786040741c6
CPYTHON_LIBPANELW_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/libpanelw-6.6_p20260516-r0.apk
CPYTHON_LIBPANELW_SHA256 := a6912c654c821db4f8a801321709205bd482b0e515b862f2d02045e21b73d97d
CPYTHON_LIBSSL3_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/libssl3-3.5.10-r0.apk
CPYTHON_LIBSSL3_SHA256 := 48f49e5943321632c10d331fe6b27e4e5340df1573f5ee3a42fbe37b63311dc4
CPYTHON_LIBSTDCXX_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/libstdc++-15.2.0-r5.apk
CPYTHON_LIBSTDCXX_SHA256 := 2302e766d4e4926038ec166ecb85837ee884576115236ddb565e3a5fca4a11d7
CPYTHON_MPDECIMAL_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/mpdecimal-4.0.1-r0.apk
CPYTHON_MPDECIMAL_SHA256 := 358959600f99f58deee30ca9089c7f6f0f1bd73cc0021e321a7dbf6f735935c6
CPYTHON_MUSL_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/musl-1.2.6-r3.apk
CPYTHON_MUSL_SHA256 := 2e17864102278d9049c3a56f1bceed9e8cf287065617e579325123443daed8a5
CPYTHON_NCURSES_TERMINFO_BASE_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/ncurses-terminfo-base-6.6_p20260516-r0.apk
CPYTHON_NCURSES_TERMINFO_BASE_SHA256 := e0c546b9461bdce206a90bc720cb69aa4628b5a5b8d908c3e5084e00f28f6a9d
CPYTHON_PY3_PIP_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/py3-pip-26.1.2-r1.apk
CPYTHON_PY3_PIP_SHA256 := 4d38cd6478c664927df62c3412f33c2b6eec0727fa2d0e7dc23433ee3090e400
CPYTHON_PY3_PIP_PYC_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/py3-pip-pyc-26.1.2-r1.apk
CPYTHON_PY3_PIP_PYC_SHA256 := b63029148e81413e076f27e29ef856e2379b767bfd0a9ec966c9f0c7db0cc06f
CPYTHON_PYTHON3_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/python3-3.14.11-r0.apk
CPYTHON_PYTHON3_SHA256 := 430933ea0553f69f602f227f6784f80c3656277372b09db084c6a905dd403872
CPYTHON_PYTHON3_PYCACHE_PYC0_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/python3-pycache-pyc0-3.14.11-r0.apk
CPYTHON_PYTHON3_PYCACHE_PYC0_SHA256 := d464278303936046ceeff9e568d37afee41e2cceb9ac52a57571f77e5ef95f56
CPYTHON_READLINE_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/readline-8.3.3-r1.apk
CPYTHON_READLINE_SHA256 := 9f0ae0923c02b0d6aba62e9173542b65396ba3f0efefcbf087ea32f1120e7b34
CPYTHON_SQLITE_LIBS_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/sqlite-libs-3.54.1-r1.apk
CPYTHON_SQLITE_LIBS_SHA256 := 16c0b81b2fc1ef923a95cdc483d938c6a0450c650b03f8c4d8ac313f2bf348d7
CPYTHON_XZ_LIBS_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/xz-libs-5.8.5-r0.apk
CPYTHON_XZ_LIBS_SHA256 := 1aeb4822fb375c07d32d35170993a31a1c533b270ee6f408eb0c117b65782476
CPYTHON_ZLIB_URL := https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/zlib-1.4-r0.apk
CPYTHON_ZLIB_SHA256 := d3e30d012a3445222b0b4a28f1d4d97ce67387f8b48561921111696da174f0de
