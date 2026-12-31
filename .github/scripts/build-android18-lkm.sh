#!/usr/bin/env bash
set -euo pipefail

# The generated headers, symbol CRCs and Kbuild sources must describe one GKI.
gki="https://ci.android.com/builds/submitted/${GKI_BUILD:?}/kernel_aarch64/latest/raw"
revision=af63e347589d2845d9db5a2775388cdc966b2a12
ack=https://android.googlesource.com/kernel/common
export PATH="/usr/lib/llvm-19/bin:$PATH"
export LC_ALL=C
src="$PWD/LKM-Source"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

fetch() {
    curl -fsSL --retry 3 --max-time 180 -o "$2" "$1"
}

fetch "$gki/Image" Image
fetch "$gki/kernel-headers.tar.gz" kernel-headers.tar.gz
fetch "$gki/kernel_aarch64_Module.symvers" Module.symvers
sha256sum -c <<'EOF'
8ac669eec8ba71aee0ce030a53673dc8731028aa516fa8a7d550c58ea63a6fae  Image
3bbaf3df71eece40747f0141a7b408958ced3036c49dcdaf3ce35b3e3c131584  kernel-headers.tar.gz
c399dab910824399b13628f2b961ba1c04586909ae50e645b9910ecd5c494922  Module.symvers
EOF

tar -xzf kernel-headers.tar.gz kernel-headers/{arch/arm64,include,scripts}
mv Module.symvers kernel-headers/
cd kernel-headers
for file in Makefile arch/arm64/Makefile; do
    fetch "$ack/+/$revision/$file?format=TEXT" "$file.b64"
    base64 -d "$file.b64" > "$file"
done
fetch "$ack/+archive/$revision/scripts.tar.gz" scripts.tar.gz
tar -xmzf scripts.tar.gz -C scripts

# Restore Kbuild's make variables from the GKI image's embedded config.
scripts/extract-ikconfig ../Image > .config
grep -Fx 'CONFIG_ANDROID_BINDER_IPC_RUST=y' .config
mkdir -p include/config
# Kbuild checks rustc_cfg even for C-only external modules. Match Kconfig's
# --cfg flags for enabled tristates and preserve quoted string values.
awk -F= '/^CONFIG_/ {
    value = substr($0, length($1) + 2)
    if (value == "y" || value == "m") print "--cfg=" $1
    if (value !~ /^"/) value = "\"" value "\""
    print "--cfg=" $1 "=" value
}' .config > include/generated/rustc_cfg
sed -n '/^CONFIG_/{s/="\(.*\)"$/=\1/;p}' .config > include/config/auto.conf
cut -d'"' -f2 include/generated/utsrelease.h > include/config/kernel.release

# Android's headers include the generated offsets but omit the host utilities.
gcc -O2 -Iscripts/include scripts/basic/fixdep.c -o scripts/basic/fixdep
gcc -O2 -Iscripts/include scripts/mod/{modpost,file2alias,sumversion,symsearch}.c -o scripts/mod/modpost
gcc -O2 -Iscripts/include scripts/gendwarfksyms/*.c -o scripts/gendwarfksyms/gendwarfksyms -ldw -lelf -lz
clang --target=aarch64-linux-gnu -E -P -x assembler-with-cpp \
    -D__ASSEMBLY__ -DLINKER_SCRIPT -D__KERNEL__ -include include/linux/kconfig.h \
    -Iarch/arm64/include -Iarch/arm64/include/generated -Iinclude -Iinclude/generated \
    -Iarch/arm64/include/uapi -Iinclude/uapi -Iinclude/generated/uapi \
    scripts/module.lds.S -o scripts/module.lds

mkdir ../module
cp "$src"/{Makefile,*.c,*.h} ../module/
make -j"$(nproc)" ARCH=arm64 LLVM=1 CROSS_COMPILE=aarch64-linux-gnu- \
    M="$work/module" REKERNEL_VERSION="${REKERNEL_VERSION:-snapshot}" modules
grep -E '(^|/)rekernel_rust_binder\.o$' ../module/rekernel.mod
mkdir -p "$src/out"
llvm-strip -d -o "$src/out/${OUTPUT_NAME:?}" ../module/rekernel.ko
