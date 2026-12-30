#!/bin/bash

while [ $# -gt 0 ]
do
    case $1 in
    -i|--install) dkms_action='install';;
    -k|--kernel) dkms_kernel=$2; [[ -z $dkms_kernel ]] && echo '-k|--kernel must be followed by a kernel version' && exit 1;;
    -r|--remove) dkms_action='remove';;
    -u|--uninstall) dkms_action='remove';;
    (-*) echo "$0: error - unrecognized option $1" 1>&2; exit 1;;
    (*) break;;
    esac
    shift
done

if [[ $dkms_action == 'install' ]]; then
    bash dkms.sh
    exit
elif [[ $dkms_action == 'remove' ]]; then
    bash dkms.sh -r
    exit
fi

[[ -n $dkms_kernel ]] && uname_r=$dkms_kernel || uname_r=$(uname -r)
kernel_version=$(echo $uname_r | cut -d '-' -f1) #ie 6.4.15

major_version=$(echo $kernel_version | cut -d '.' -f1)
minor_version=$(echo $kernel_version | cut -d '.' -f2)
major_minor=${major_version}${minor_version}
kernel_short_version="$major_version.$minor_version" #ie 5.2

build_dir="build"
patch_dir='patch_bluetooth'
bluetooth_dir="$build_dir/bluetooth"

[[ -d $bluetooth_dir ]] && rm -rf $bluetooth_dir
[[ ! -d $build_dir ]] && mkdir $build_dir

# Cache kernel source outside the DKMS staging directory, which is recreated
# for every build/kernel update.
if [[ -n ${MACBOOK12_BLUETOOTH_CACHE:-} ]]; then
    cache_dir="$MACBOOK12_BLUETOOTH_CACHE"
elif (( EUID == 0 )); then
    cache_dir="/var/cache/macbook12-bluetooth"
else
    cache_dir="$build_dir/cache"
fi
mkdir -p "$cache_dir"

# Official upstream first, then mirrors. curl's speed limit makes a throttled
# mirror fail over instead of downloading at a few KB/s for hours.
mirror_roots=(
    "https://cdn.kernel.org/pub/linux/kernel"
    "https://mirrors.ustc.edu.cn/kernel.org/linux/kernel"
    "https://mirrors.aliyun.com/linux-kernel"
    "https://mirrors.tuna.tsinghua.edu.cn/kernel"
)

download() {
    local url="$1"
    local destination="$2"

    if command -v curl >/dev/null; then
        curl --fail --location --retry 2 --connect-timeout 15 \
            --speed-time 30 --speed-limit 10240 \
            --silent --show-error --output "$destination" "$url"
    elif command -v wget >/dev/null; then
        wget --quiet --tries=2 --timeout=30 --output-document="$destination" "$url"
    else
        echo "Install curl or wget to download the matching kernel source." >&2
        return 127
    fi
}

download_kernel() {
    local ver="$1"
    local file="linux-$ver.tar.xz"
    local dst="$cache_dir/$file"
    local tmp="$dst.part"
    local root

    if [[ -s $dst ]] && xz -t "$dst" 2>/dev/null; then
        echo "Using cached $dst"
        return 0
    fi
    rm -f "$dst" "$tmp"

    for root in "${mirror_roots[@]}"; do
        echo "Downloading $file from $root"
        if download "$root/v$major_version.x/$file" "$tmp" \
            && xz -t "$tmp" 2>/dev/null; then
            mv -f "$tmp" "$dst"
            return 0
        fi
        rm -f "$tmp"
    done
    return 1
}

if ! download_kernel "$kernel_version"; then
    # if first attempt fails, attempt to download linux-x.x.tar.xz kernel
    kernel_version=$kernel_short_version
    if ! download_kernel "$kernel_version"; then
        echo "kernel could not be downloaded...exiting" >&2
        exit 1
    fi
fi
kernel_tar="$cache_dir/linux-$kernel_version.tar.xz"

# remove old kernel tar.xz archives
find "$build_dir" -maxdepth 1 -type f -name 'linux-*.tar.xz' -delete 2>/dev/null || true
find "$cache_dir" -maxdepth 1 -type f -name 'linux-*.tar.xz' \
    ! -name "linux-$kernel_version.tar.xz" -delete 2>/dev/null || true

tar --strip-components=2 -xvf "$kernel_tar" --directory=build/ "linux-$kernel_version/drivers/bluetooth"
mv $bluetooth_dir/Makefile $bluetooth_dir/Makefile.orig
cp -p $bluetooth_dir/hci_bcm.c $bluetooth_dir/hci_bcm.c.orig
cp $patch_dir/Makefile $bluetooth_dir/
[[ $(echo "$kernel_short_version" | grep '^5\.[0-1]$') ]] && cp $patch_dir/hci_bcm.kernel_5.0_5.1.c $bluetooth_dir/hci_bcm.c
pushd $bluetooth_dir > /dev/null

########################################### patch hci_bcm.c ###############################################
#patch hci_bcm.c according to
#https://github.com/christophgysin/linux/commit/ddf622a0a19697af473051c8019fffc1eb66efe7

#hci_bcm.c
#remove the following (consecutive) lines

#       err = dev->set_device_wakeup(dev, powered);
#       if (err)
#               goto err_revert_shutdown;
#

sed -i '/err = dev->set_device_wakeup(dev, powered);/,+3 d' hci_bcm.c

#err_revert_shutdown:
#       dev->set_shutdown(dev, !powered);

sed -i '/^err_revert_shutdown:$/,+1 d' hci_bcm.c
###########################################################################################################
popd > /dev/null

# DKMS runs this script as PRE_BUILD with -k, then builds the module itself
# with KERNELRELEASE set to the target kernel. Building here would compile
# against the running kernel and install the wrong module into its updates dir.
if [[ -n ${dkms_kernel:-} ]]; then
    exit 0
fi

update_dir="/lib/modules/$(uname -r)/updates"
[[ ! -d $update_dir ]] && mkdir $update_dir
make
make install
echo -e "\ncontents of $update_dir" && ls -lA $update_dir
exit 0
