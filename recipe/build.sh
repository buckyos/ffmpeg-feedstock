#!/bin/bash
set -ex

# 2026/07 hmaarrfk
# conda-forge-ci-setup 4.25.0 started exporting the uppercase environment
# variables HOST_PLATFORM / TARGET_PLATFORM / BUILD_PLATFORM on Windows.
# Windows cmd.exe treats environment variable names case-insensitively, so
# the uppercase TARGET_PLATFORM collides with conda-build's lowercase
# target_platform and the stored name flips to uppercase. The msys2 bash
# used for the Windows build is case-sensitive, so the lowercase
# target_platform this script relies on ends up empty, which silently
# skipped the entire win-64 branch below and broke the build.
# Restore the lowercase variables from their uppercase counterparts.
# https://github.com/conda-forge/ffmpeg-feedstock/pull/385
if [[ -z "${target_platform:-}" && -n "${TARGET_PLATFORM:-}" ]]; then
  target_platform="${TARGET_PLATFORM}"
fi

# unset the SUBDIR variable since it changes the behavior of make here
unset SUBDIR

# unset the sdl2 environment variable (set to 2 by conda-build) as somehow interferes
# with the ffmpeg's configure script, see https://github.com/conda-forge/ffmpeg-feedstock/pull/308#issuecomment-2644150512
unset sdl2
unset svt_av1

extra_args=""
if [[ "$CONDA_BUILD_CROSS_COMPILATION" == "1" ]]; then
  if [[ "$ARCH" == "64" ]]; then
    ARCH=x86_64
  fi
  case "$target_platform" in
    linux-*)
      OS=linux
      ;;
    osx-*)
      OS=darwin
      ;;
    *)
      echo "unknown OS for cross compile"
      exit 1
      ;;
  esac
  extra_args="${extra_args} --enable-cross-compile --arch=$ARCH --target-os=$OS --cross-prefix=$HOST- --host-cc=$CC_FOR_BUILD"
fi

if [[ "${target_platform}" == "win-64" ]]; then
  # 2022/07 hmaarrfk
  # Specifying these extra flags for osx and linux
  # seems to cause things to fail since FFmpeg
  # expects cc to be the ld
  # # https://github.com/FFmpeg/FFmpeg/blob/master/configure#L4894
  # the LDFLAGs on Unix contain the -Wl, prefix, and thus
  # are incompatible with the direct ld command
  # Thus we avoid specifying ld for the unix platforms
  extra_args="${extra_args} --ld=${LD}"

  # ffmpeg 9.0's configure fails any link test whose output contains an
  # lld-link "ignoring unknown argument" warning. Our LDFLAGS hold GNU-style
  # clang driver flags that lld-link has always warned about and ignored, so
  # keep only the library search paths, translated to lld-link syntax.
  new_ldflags=""
  for flag in ${LDFLAGS}; do
    case "${flag}" in
      -L*) new_ldflags="${new_ldflags} -libpath:${flag#-L}";;
    esac
  done
  export LDFLAGS="${new_ldflags}"

  extra_args="${extra_args} --target-os=win64"
  extra_args="${extra_args} --enable-cross-compile"
  extra_args="${extra_args} --toolchain=msvc"
  extra_args="${extra_args} --host-cc=${CC}"
  extra_args="${extra_args} --extra-libs=ucrt.lib --extra-libs=vcruntime.lib --extra-libs=oldnames.lib"
  extra_args="${extra_args} --strip=llvm-strip"
  # Through, locally, I get
  #    This app can't run on your PC
  # and access denied on the terminal
  # I cannot even run llvm-strip on the terminal
  extra_args="${extra_args} --disable-stripping"

  # ffmpeg by default attempts to link to libm
  # but that doesn't exist for windows
  extra_args="${extra_args} --host-extralibs="

  # Delete line that includes unistd.h from zconf. we should patch this
  # better for LLVM compatibility
  # I submitted a ticket upstream
  # https://github.com/madler/zlib/issues/674
  # cp ${PREFIX}/include/zconf.h zconf.h.backup
  # sed -i "/unistd/d" ${PREFIX}/include/zconf.h
  if [[ ! -f "${PREFIX}/include/unistd.h" ]]; then
      UNISTD_CREATED=1
      touch "${PREFIX}/include/unistd.h"
  fi

  # Add pkgconfig from the prefix to search through it correctly
  export PKG_CONFIG_PATH=${PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH}

  # conda-forge's win-64 zimg is built with MSBuild and ships no
  # zimg.pc, but configure finds libzimg through pkg-config. Describe the
  # installed zimg.lib / zimg.h for this build only; removed after make install.
  if [[ ! -f "${PREFIX}/lib/pkgconfig/zimg.pc" ]]; then
    ZIMG_PC_CREATED=1
    zimg_version=$(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "${PREFIX}"/../conda-meta/zimg-*.json "${PREFIX}"/conda-meta/zimg-*.json 2>/dev/null | head -1)
    mkdir -p "${PREFIX}/lib/pkgconfig"
    {
      echo "prefix=${PREFIX}"
      echo 'libdir=${prefix}/lib'
      echo 'includedir=${prefix}/include'
      echo
      echo 'Name: zimg'
      echo 'Description: Scaling, colorspace conversion, and dithering library'
      echo "Version: ${zimg_version:-3.0.6}"
      echo 'Libs: -L${libdir} -lzimg'
      echo 'Cflags: -I${includedir}'
    } > "${PREFIX}/lib/pkgconfig/zimg.pc"
    cat "${PREFIX}/lib/pkgconfig/zimg.pc"
  fi
  PKG_CONFIG="${BUILD_PREFIX}/Library/bin/pkg-config"

  # BuckyOS fork: conda-forge has no win-64 libass, so build one here (the second
  # source of meta.yaml) as a static library in a prefix of its own. It ends up
  # inside avfilter; nothing of it is installed.
  # Its options are those of conda-forge's libass on the other platforms: fonts come
  # from fontconfig, there is no libunibreak. DirectWrite is off because libass would
  # prefer it to fontconfig, and it sees only the fonts installed in Windows, not the
  # ones a fontconfig configuration names.
  libass_prefix="${SRC_DIR}/libass-install"
  (
    # The flags of the environment are clang's; meson drives clang-cl.
    unset CFLAGS CXXFLAGS CPPFLAGS LDFLAGS
    export CC=clang-cl CC_LD=lld-link AR=llvm-lib
    PKG_CONFIG=$(cygpath -m "${PKG_CONFIG}.exe")
    export PKG_CONFIG
    meson setup libass/build libass \
        --prefix="$(cygpath -m "${libass_prefix}")" \
        --libdir=lib \
        --buildtype=release \
        --default-library=static \
        --wrap-mode=nofallback \
        -Db_vscrt=md \
        -Dasm=enabled \
        -Dfontconfig=enabled \
        -Ddirectwrite=disabled \
        -Dlibunibreak=disabled \
        || { cat libass/build/meson-logs/meson-log.txt; exit 1; }
    meson install -C libass/build
  )
  # meson calls a static library libass.a; ffmpeg's configure turns -lass into ass.lib
  if [[ ! -f "${libass_prefix}/lib/ass.lib" ]]; then
    cp "${libass_prefix}/lib/libass.a" "${libass_prefix}/lib/ass.lib"
  fi
  export PKG_CONFIG_PATH="${libass_prefix}/lib/pkgconfig:${PKG_CONFIG_PATH}"
  extra_args="${extra_args} --enable-libass"

  # I'm not sure, but it seems like
  # their hacky way of silencing things is messing with the AR command
  # Especially as it is called in compat/windows/makedef
  # https://github.com/FFmpeg/FFmpeg/blob/master/ffbuild/common.mak#L21
  # I think their hacky silence is corrupting later on AR commands invoked
  # from shells with a @printf statement
  # To avoid hacky patches, I'm just going to make it verbose, always.
  # maybe related to https://trac.ffmpeg.org/ticket/6620
  export V=1
elif [[ "${target_platform}" == linux-* ]]; then
  PKG_CONFIG="${BUILD_PREFIX}/bin/pkg-config"
  extra_args="${extra_args} --disable-gnutls"
  extra_args="${extra_args} --enable-libvpx"
  extra_args="${extra_args} --enable-libass"
  if [[ "${target_platform}" != "linux-ppc64le" ]]; then
    extra_args="${extra_args} --enable-libplacebo"
  fi
  extra_args="${extra_args} --enable-pthreads"
  extra_args="${extra_args} --enable-alsa"
  extra_args="${extra_args} --enable-libpulse"
  if [[ "${target_platform}" == "linux-64" ]]; then
    extra_args="${extra_args} --enable-libvpl"
    extra_args="${extra_args} --enable-vaapi"
  fi
elif [[ "${target_platform}" == osx-* ]]; then
  if [[ "${target_platform}" == osx-arm64 ]]; then
    extra_args="${extra_args} --enable-neon"
  else
    extra_args="${extra_args} --enable-videotoolbox"
  fi
  extra_args="${extra_args} --disable-gnutls"
  extra_args="${extra_args} --enable-libvpx"
  extra_args="${extra_args} --enable-libass"
  extra_args="${extra_args} --enable-libplacebo"
  extra_args="${extra_args} --enable-pthreads"
  # See https://github.com/conda-forge/ffmpeg-feedstock/pull/115
  # why this flag needs to be removed.
  sed -i.bak s/-Wl,-single_module// configure
  PKG_CONFIG="${BUILD_PREFIX}/bin/pkg-config"
fi

# enable OpenVINO to optimize AI tasks of avfilter component
# OpenVINO discontinued macOS x86 support as of the 2026.1 release, so
# libopenvino is no longer available for osx-64.
# https://github.com/openvinotoolkit/openvino/releases/tag/2026.1.0
if [[ "${target_platform}" == linux-ppc64le ]] || [[ "${target_platform}" == win-64 ]] || [[ "${target_platform}" == osx-64 ]]; then
    extra_args="${extra_args} --disable-libopenvino"
else
    extra_args="${extra_args} --enable-libopenvino"
fi

if [[ "${license_family}" == "gpl" ]]; then
    extra_args="${extra_args} --enable-gpl"
    extra_args="${extra_args} --enable-libx264"
    extra_args="${extra_args} --enable-libx265"

    if [[ "${target_platform}" == "win-64" ]]; then
      # seems like we don't use the same organization as
      # others for x264.
      # This may not be necessary with version 164
      # https://github.com/conda-forge/x264-feedstock/pull/28#issuecomment-1178402181
      if [[ ! -f "${PREFIX}/lib/libx264.lib" ]]; then
        cp ${PREFIX}/lib/x264.lib ${PREFIX}/lib/libx264.lib
        LIBX264_LIB_CREATED=1
      fi
    fi
else
    extra_args="${extra_args} --disable-gpl"
fi

./configure \
        --prefix="${PREFIX}" \
        --cc=${CC} \
        --cxx=${CXX} \
        --nm=${NM} \
        --ar=${AR} \
        --disable-doc \
        --enable-openssl \
        --enable-demuxer=dash \
        --enable-hardcoded-tables \
        --enable-libfreetype \
        --enable-libharfbuzz \
        --enable-libfontconfig \
        --enable-libopenh264 \
        --enable-libdav1d \
        ${extra_args} \
        --enable-libmp3lame \
        --enable-libaom \
        --enable-libsvtav1 \
        --enable-libxml2 \
        --enable-pic \
        --enable-shared \
        --disable-static \
        --enable-version3 \
        --enable-zlib \
        --enable-libvorbis \
        --enable-libopus \
        --enable-librsvg \
        --enable-libjxl \
        --enable-libzimg \
        --enable-libwebp \
        --enable-ffplay \
        --enable-vulkan \
        --pkg-config=${PKG_CONFIG} \
        || { if [[ ${CI} != "" ]]; then cat ffbuild/config.log; fi; exit 1; }

if [[ "${target_platform}" == win-* ]]; then
  # Don't install the def files, but intall the lib files instead
  sed -i 's/SLIB_INSTALL_EXTRA_LIB=$(SLIBNAME_WITH_MAJOR:$(SLIBSUF)=.def)/SLIB_INSTALL_EXTRA_LIB=$(SLIBNAME:$(SLIBSUF)=.lib)/' ffbuild/config.mak
  # install the lib files in the lib directory, not bin
  sed -i 's/SLIB_INSTALL_EXTRA_SHLIB=$(SLIBNAME:$(SLIBSUF)=.lib)/SLIB_INSTALL_EXTRA_SHLIB=/' ffbuild/config.mak

  # Their default DLLs include the version in the dll name
  # If we want to, we can uncomment the lines below to remove the version from the dll name
  # we don't need those version numbers because conda is our package manager
  # sed -i 's/SLIB_INSTALL_NAME=$(SLIBNAME_WITH_MAJOR)/SLIB_INSTALL_NAME=$(SLIBNAME)/' ffbuild/config.mak
  # sed -i 's/SLIBNAME_WITH_VERSION=$(SLIBPREF)$(FULLNAME)-$(LIBVERSION)$(SLIBSUF)/SLIBNAME_WITH_VERSION=$(SLIBNAME)/' ffbuild/config.mak
  # sed -i 's/SLIBNAME_WITH_MAJOR=$(SLIBPREF)$(FULLNAME)-$(LIBMAJOR)$(SLIBSUF)/SLIBNAME_WITH_MAJOR=$(SLIBNAME)/' ffbuild/config.mak
fi

if [[ ${CI} != "" ]]; then cat ffbuild/config.mak; fi

make -j${CPU_COUNT}
make install

if [[ "${target_platform}" == win-* ]]; then
  if [[ "${UNISTD_CREATED}" == "1" ]]; then
      rm -f "${PREFIX}/include/unistd.h"
  fi
  if [[ "${ZIMG_PC_CREATED}" == "1" ]]; then
      rm -f "${PREFIX}/lib/pkgconfig/zimg.pc"
  fi
  if [[ "${LIBX264_LIB_CREATED}" == "1" ]]; then
    rm -f ${PREFIX}/lib/libx264.lib
  fi
fi
