#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0 OR MIT
set -CeEuo pipefail
IFS=$'\n\t'

retry() {
  for i in {1..10}; do
    if "$@"; then
      return 0
    else
      sleep "${i}"
    fi
  done
  "$@"
}
bail() {
  printf '::error::%s\n' "$*"
  exit 1
}
warn() {
  printf '::warning::%s\n' "$*"
}
info() {
  printf >&2 'info: %s\n' "$*"
}
_sudo() {
  if type -P sudo >/dev/null; then
    sudo "$@"
  else
    "$@"
  fi
}
download_and_checksum() {
  local url="${1:?}"
  local checksum="${2:?}"
  retry curl --proto '=https' --tlsv1.2 -fsSL --retry 10 "${url}" -o tmp
  if type -P sha256sum >/dev/null; then
    sha256sum -c - >/dev/null <<<"${checksum} *tmp"
  elif type -P shasum >/dev/null; then
    # GitHub-hosted macOS runner does not install GNU Coreutils by default.
    # https://github.com/actions/runner-images/issues/90
    shasum -a 256 -c - >/dev/null <<<"${checksum} *tmp"
  else
    warn "checksum requires 'sha256sum' or 'shasum' command; consider installing one of them; skipped checksum for $(basename -- "${url}")"
  fi
}
apt_update() {
  retry _sudo apt-get -o Acquire::Retries=10 -qq update
  apt_updated=1
}
apt_install() {
  if [[ -z "${apt_updated:-}" ]]; then
    apt_update
  fi
  retry _sudo apt-get -o Acquire::Retries=10 -o Dpkg::Use-Pty=0 install -y --no-install-recommends "$@"
}
dnf_install() {
  retry _sudo "${dnf}" install -y "$@"
}
pacman_install() {
  retry _sudo pacman -Sy --noconfirm "$@"
}
apk_install() {
  if type -P sudo >/dev/null; then
    retry sudo apk --no-cache add "$@"
  elif type -P doas >/dev/null; then
    retry doas apk --no-cache add "$@"
  else
    retry apk --no-cache add "$@"
  fi
}
sys_install() {
  case "${base_distro}" in
    debian) apt_install "$@" ;;
    fedora) dnf_install "$@" ;;
    arch) pacman_install "$@" ;;
    alpine) apk_install "$@" ;;
  esac
}

# Inputs
tool="${INPUT_TOOL:?}"
locked="${INPUT_LOCKED:?}"
git="${INPUT_GIT:-}"
tag="${INPUT_TAG:-}"
rev="${INPUT_REV:-}"
features="${INPUT_FEATURES:-}"
no_default_features="${INPUT_NO_DEFAULT_FEATURES:-}"
all_features="${INPUT_ALL_FEATURES:-}"

# Refs: https://github.com/rust-lang/rustup/blob/HEAD/rustup-init.sh
base_distro=''
case "$(uname -s)" in
  Linux)
    ldd_version=$(ldd --version 2>&1 || true)
    if [[ "${ldd_version}" == *'musl'* ]]; then
      host_os="linux-musl"
    else
      host_glibc_version=$(grep -E "GLIBC|GNU libc" <<<"${ldd_version}")
      host_glibc_version="${host_glibc_version##* }"
      host_os="linux-gnu-${host_glibc_version}"
    fi
    if [[ -e /etc/redhat-release ]]; then
      # /etc/os-release is available on RHEL/CentOS 7+
      base_distro=fedora
    elif [[ -e /etc/debian_version ]]; then
      # /etc/os-release is available on Debian 7+
      base_distro=debian
    elif [[ -e /etc/os-release ]]; then
      if grep -Eq '^ID_LIKE=' /etc/os-release; then
        base_distro=$(grep -E '^ID_LIKE=' /etc/os-release | cut -d= -f2)
        case "${base_distro}" in
          *debian*) base_distro=debian ;;
          *fedora*) base_distro=fedora ;;
          *arch*) base_distro=arch ;;
          *alpine*) base_distro=alpine ;;
        esac
      else
        base_distro=$(grep -E '^ID=' /etc/os-release | cut -d= -f2)
      fi
      base_distro="${base_distro//\"/}"
    fi
    case "${base_distro}" in
      fedora)
        dnf=dnf
        if ! type -P dnf >/dev/null; then
          if type -P microdnf >/dev/null; then
            # fedora-based distributions have "minimal" images that
            # use microdnf instead of dnf.
            dnf=microdnf
          else
            # If neither dnf nor microdnf is available, it is
            # probably an RHEL7-based distribution that does not
            # have dnf installed by default.
            dnf=yum
          fi
        fi
        ;;
    esac
    # tar is required by actions/cache
    case "${base_distro}" in
      debian | fedora | arch)
        if ! type -P tar >/dev/null; then
          printf '::group::Install packages required for actions/cache (tar)\n'
          sys_install tar
          printf '::endgroup::\n'
        fi
        ;;
      # Always install to work around "/bin/tar: unrecognized option: posix" warning from actions/cache.
      alpine)
        printf '::group::Install packages required for actions/cache (tar)\n'
        sys_install tar
        printf '::endgroup::\n'
        ;;
    esac
    ;;
  Darwin) host_os=macos ;;
  MINGW* | MSYS* | CYGWIN* | Windows_NT)
    host_os=windows
    home="${HOME:-}"
    if [[ -z "${home}" ]]; then
      # https://github.com/IBM/actionspz/issues/30
      home=$(realpath ~)
      export HOME="${home}"
    fi
    if [[ "${home}" == "/home/"* ]]; then
      if [[ -d "${home/\/home\///c/Users/}" ]]; then
        # MSYS2 https://github.com/taiki-e/install-action/pull/518#issuecomment-2160736760
        home="${home/\/home\///c/Users/}"
      elif [[ -d "${home/\/home\///cygdrive/c/Users/}" ]]; then
        # Cygwin https://github.com/taiki-e/install-action/issues/224#issuecomment-1720196288
        home="${home/\/home\///cygdrive/c/Users/}"
      else
        warn "\$HOME starting /home/ (${home}) on Windows bash is usually fake path, this may cause checkout issue"
      fi
    fi
    mkdir -p -- "${home}/.cache-cargo-install-action"
    # See action.yml.
    printf '' >|"${home}/.cache-cargo-install-action/init"
    ;;
  *) bail "unrecognized OS type '$(uname -s)'" ;;
esac
host_arch="$(uname -m)"
case "${host_arch}" in
  aarch64 | arm64) host_arch=aarch64 ;;
  # On these platforms, we can just use the result of `uname -m` as host_arch.
  xscale | arm | armv*l | loongarch64 | ppc | ppc64 | ppc64le | riscv64 | s390x | sun4v) ;;
  # Ignore MIPS for now, as we also need to detect endianness.
  mips | mips64) bail "MIPS runner is not supported yet by this action; if you need support for this platform, please submit an issue at <https://github.com/taiki-e/cache-cargo-install-action>" ;;
  # GitHub Actions Runner supports x86_64/AArch64/Arm Linux and x86_64/AArch64 Windows/macOS.
  # https://github.com/actions/runner/blob/v2.332.0/.github/workflows/build.yml#L24
  # https://docs.github.com/en/actions/reference/runners/self-hosted-runners#supported-processor-architectures
  # And IBM provides runners for powerpc64le/s390x Linux.
  # https://github.com/IBM/actionspz
  # So we can assume x86_64 unless it has a known non-x86_64 uname -m result.
  *)
    host_arch=x86_64
    # Do additional check on Windows because uname -m on windows-11-arm returns "x86_64".
    if [[ "${host_os}" == "windows" ]]; then
      host=$(rustc -vV | grep -E '^host:' | cut -d' ' -f2)
      case "${host}" in
        aarch64* | arm64*) host_arch=aarch64 ;;
      esac
    fi
    ;;
esac

if [[ "${tool}" == *","* ]]; then
  bail "cache-cargo-install-action does not support specifying multiple crates yet; consider calling this action per crate"
fi
fetch=''
if [[ "${tool}" == *"@"* ]]; then
  if [[ -n "${git}" ]]; then
    bail "<tool>@<version> syntax is not supported with 'git' input option"
  fi
  version="${tool#*@}"
  tool="${tool%@*}"
  if [[ ! "${version}" =~ ^([1-9][0-9]*\.[0-9]+\.[0-9]+|0\.[1-9][0-9]*\.[0-9]+|^0\.0\.[0-9]+)(-[0-9A-Za-z\.-]+)?(\+[0-9A-Za-z\.-]+)?$|^latest$ ]]; then
    if [[ ! "${version}" =~ ^([1-9][0-9]*(\.[0-9]+(\.[0-9]+)?)?|0\.[1-9][0-9]*(\.[0-9]+)?|^0\.0\.[0-9]+)(-[0-9A-Za-z\.-]+)?(\+[0-9A-Za-z\.-]+)?$|^latest$ ]]; then
      bail "cache-cargo-install-action does not support non-semver version: '${version}'"
    fi
    fetch='1'
  fi
elif [[ -n "${git}" ]]; then
  if [[ -n "${tag}" ]] && [[ -n "${rev}" ]]; then
    bail "'tag' and 'rev' input options cannot be used together"
  fi
  if [[ -z "${tag}" ]] && [[ -z "${rev}" ]]; then
    bail "'git' input option currently requires one of 'tag' or 'rev' input option"
  fi
  version=''
else
  version=latest
fi

case "${locked}" in
  true)
    locked=--locked
    locked_key=''
    ;;
  false)
    locked=''
    locked_key=-locked-false
    ;;
  *) bail "'locked' input option must be 'true' or 'false': '${locked}'" ;;
esac

case "${features}" in
  '') features_flag='' ;;
  *) features_flag="--features=${features}" ;;
esac

case "${no_default_features}" in
  true)
    no_default_features_flag='--no-default-features'
    ;;
  false)
    no_default_features_flag=''
    ;;
  *) bail "'no-default-features' input option must be 'true' or 'false': '${no_default_features}'" ;;
esac

case "${all_features}" in
  true)
    all_features_flag='--all-features'
    ;;
  false)
    all_features_flag=''
    ;;
  *) bail "'all-features' input option must be 'true' or 'false': '${all_features}'" ;;
esac

if [[ "${version}" == "latest" ]] || [[ -n "${fetch}" ]]; then
  install_action_dir="${HOME}/.cache-cargo-install-action"
  case "${host_os}" in
    linux*)
      if ! type -P jq >/dev/null || ! type -P curl >/dev/null; then
        case "${base_distro}" in
          debian | fedora | arch | alpine)
            printf '::group::Install packages required for installation (jq and/or curl)\n'
            sys_packages=()
            if ! type -P curl >/dev/null; then
              sys_packages+=(ca-certificates curl)
            fi
            if [[ "${dnf:-}" == "yum" ]]; then
              # On RHEL7-based distribution jq requires EPEL
              if ! type -P jq >/dev/null; then
                sys_packages+=(epel-release)
                sys_install "${sys_packages[@]}"
                sys_install jq --enablerepo=epel
              else
                sys_install "${sys_packages[@]}"
              fi
            else
              if ! type -P jq >/dev/null; then
                # https://github.com/taiki-e/install-action/issues/521
                if [[ "${base_distro}" == "arch" ]]; then
                  sys_packages+=(glibc)
                fi
                sys_packages+=(jq)
              fi
              sys_install "${sys_packages[@]}"
            fi
            printf '::endgroup::\n'
            ;;
          *) warn "cache-cargo-install-action requires jq and curl on non-Debian/Fedora/Arch/Alpine-based Linux" ;;
        esac
      fi
      ;;
    macos)
      if ! type -P jq >/dev/null || ! type -P curl >/dev/null; then
        warn "cache-cargo-install-action requires jq and curl on macOS"
      fi
      ;;
    windows)
      if ! type -P curl >/dev/null; then
        warn "cache-cargo-install-action requires curl on Windows"
      fi
      if [[ -f "${install_action_dir}/jq/bin/jq.exe" ]]; then
        jq() { "${install_action_dir}/jq/bin/jq.exe" -b "$@"; }
      elif type -P jq >/dev/null; then
        # https://github.com/jqlang/jq/issues/1854
        _tmp=$(jq -r .a <<<'{}' | wc -c)
        if [[ "${_tmp}" != 5 ]]; then
          _tmp=$({ jq -b -r .a 2>/dev/null <<<'{}' || true; } | wc -c)
          if [[ "${_tmp}" == 5 ]]; then
            jq() { command jq -b "$@"; }
          else
            jq() { command jq "$@" | tr -d '\r'; }
          fi
        fi
      else
        printf '::group::Install packages required for installation (jq)\n'
        mkdir -p -- "${install_action_dir}/jq/bin"
        url='https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-windows-amd64.exe'
        checksum='a6fc67fedaf9128a3309a1e2ebb8b986aeccf70122ee46d2cb4849e423f0c627'
        (
          cd -- "${install_action_dir}/jq/bin"
          download_and_checksum "${url}" "${checksum}"
          mv -- tmp jq.exe
        )
        printf '::endgroup::\n'
        jq() { "${install_action_dir}/jq/bin/jq.exe" -b "$@"; }
      fi
      ;;
    *) bail "unsupported host OS '${host_os}'" ;;
  esac

  crate_info=$(retry curl --user-agent "${ACTION_USER_AGENT}" --proto '=https' --tlsv1.2 -fsSL --retry 10 "https://crates.io/api/v1/crates/${tool}")
  case "${version}" in
    latest)
      version=$(jq -r '.crate.max_stable_version' <<<"${crate_info}")
      if [[ "${version}" == "null" ]]; then
        bail "no stable version found for ${tool}; if you want to install a pre-release version, please specify the full version"
      fi
      ;;
    *)
      if [[ ! "${version}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        bail "cache-cargo-install-action does not support non-semver version: '${version}'"
      fi
      # shellcheck disable=SC2207
      versions=($(jq -r --arg start "${version}." '.versions[] | select(.num | startswith($start)) | select(.yanked == false) | .num' <<<"${crate_info}"))
      full_version=''
      for v in ${versions[@]+"${versions[@]}"}; do
        if [[ "${v}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\+[0-9A-Za-z\.-]+)?$ ]]; then
          full_version="${v}"
          break
        fi
      done
      if [[ -z "${full_version}" ]]; then
        bail "no stable version found for ${tool} that match with '${version}.*'; if you want to install a pre-release version, please specify the full version"
      fi
      version="${full_version}"
      ;;
  esac
fi

bin_dir="${RUNNER_TOOL_CACHE}/${tool}/bin"
printf '%s\n' "${bin_dir}" >>"${GITHUB_PATH}"

if [[ -n "${git}" ]]; then
  key="${tool}-git-${tag:+"tag-${tag}"}${rev:+"rev-${rev}"}-${host_arch}-${host_os}${locked_key}-features-${features:-default}-no-default-features-${no_default_features}-all-features-${all_features}"
else
  features="${features//,/-}" # Commas are not allowed in cache key names
  key="${tool}-${version}-${host_arch}-${host_os}${locked_key}-features-${features:-default}-no-default-features-${no_default_features}-all-features-${all_features}"
fi
if [[ "${host_os}" == "windows" ]]; then
  # Distinguish archives that would restore to a different location after a workspace move.
  # Hash the full key to stay within the actions/cache key length limit.
  key_hash=$(printf '%s\0%s' "${CACHE_CARGO_INSTALL_LAYOUT:?}" "${key}" | sha256sum)
  key="${tool}-windows-${key_hash%% *}"
fi
cat >>"${GITHUB_OUTPUT}" <<EOF
tool=${tool}
version=${version}
key=${key}
path=${bin_dir}
locked=${locked}
git=${git}
tag=${tag}
rev=${rev}
features_flag=${features_flag}
no_default_features_flag=${no_default_features_flag}
all_features_flag=${all_features_flag}
EOF
