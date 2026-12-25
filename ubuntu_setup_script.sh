#!/usr/bin/env bash
# Ubuntu workstation bootstrap (Ubuntu 24.04/26.04 LTS, amd64).
# Run as your regular user: bash ubuntu_setup_script.sh [options]
# Never run the entire script with sudo.
set -Eeuo pipefail

WITH_DESKTOP=1
WITH_DOCKER=1
WITH_SERVICES=0
WITH_UPGRADE=0
WITH_DOCKER_GROUP=0
WITH_ZSH_DEFAULT=0

usage() {
    cat <<'HELP'
Usage: bash ubuntu_setup_script.sh [options]

Default: CLI/development tools, Docker Engine, and desktop applications.

  --with-services   Install MySQL, Redis, Memcached, Nginx and Grafana;
                    download the official Apache Kafka Docker image.
                    Some native services may start during installation.
  --upgrade         Run apt upgrade before installing applications.
  --no-desktop      Skip graphical applications (AWS CLI still uses Snap).
  --no-docker       Skip Docker Engine. Incompatible with --with-services
                    or --docker-group.
  --docker-group    Add your user to the docker group (root-equivalent).
  --default-zsh     Change your login shell to Zsh.
  --help            Show this help and exit.

Optional environment variables:
  GIT_NAME          Git user.name (existing value retained if unspecified).
  GIT_EMAIL         Git user.email (existing value retained if unspecified).
  JAVA_VERSION      Temurin LTS version (default: 21).
  KUBECTL_VERSION   Kubernetes client version (default: latest stable).
                    Set to vX.Y.Z matching your cluster when needed.
  NVM_VERSION       NVM Git release tag (default: v0.42.0).
  KAFKA_TAG         Apache Kafka Docker tag (default: 4.4.0).
HELP
}

while (( $# )); do
    case "$1" in
        --with-services) WITH_SERVICES=1 ;;
        --upgrade) WITH_UPGRADE=1 ;;
        --no-desktop) WITH_DESKTOP=0 ;;
        --no-docker) WITH_DOCKER=0 ;;
        --docker-group) WITH_DOCKER_GROUP=1 ;;
        --default-zsh) WITH_ZSH_DEFAULT=1 ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 1 ;;
    esac
    shift
done

log() { printf '\n[INFO] %s\n' "$*"; }
die() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }
warnings=()
warn() {
    printf '[WARNING] %s\n' "$*" >&2
    warnings+=("$*")
}

(( EUID != 0 )) || die "Run as your regular user, without sudo."
if (( ! WITH_DOCKER && (WITH_SERVICES || WITH_DOCKER_GROUP) )); then
    die "--no-docker cannot be combined with --with-services or --docker-group."
fi

# shellcheck disable=SC1091
source /etc/os-release
[[ "${ID:-}" == ubuntu ]] || die "This script targets Ubuntu, not $ID."
case "${VERSION_ID:-}" in
    24.04|26.04) ;;
    *) die "Use Ubuntu 24.04 or 26.04 LTS; other releases are not covered." ;;
esac
CODENAME="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
ARCH="$(dpkg --print-architecture)"
[[ "$ARCH" == amd64 ]] || die "This edition targets amd64 (Intel/AMD PCs)."
[[ -n "$CODENAME" ]] || die "Unable to determine Ubuntu codename."

JAVA_VERSION="${JAVA_VERSION:-21}"
NVM_VERSION="${NVM_VERSION:-v0.42.0}"
KAFKA_TAG="${KAFKA_TAG:-4.4.0}"
[[ "$JAVA_VERSION" =~ ^[0-9]+$ ]] || die "JAVA_VERSION must be numeric."
[[ "$NVM_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid NVM_VERSION."

export LC_ALL=C
export PATH="$HOME/.local/bin:/snap/bin:/usr/local/bin:$PATH"

# Keep downloaded files private and clean them up on exit.
TMP_DIR="$(mktemp -d)"
ROOT_TMP_DIR=''
cleanup() {
    rm -rf -- "$TMP_DIR"
    if [[ -n "$ROOT_TMP_DIR" ]]; then
        sudo -n rm -rf -- "$ROOT_TMP_DIR" || printf 'Remove temporary package directory manually: %s\n' "$ROOT_TMP_DIR" >&2
    fi
}
trap cleanup EXIT
trap 'printf "\n[ERROR] Setup stopped at line %s. Resolve the error and rerun.\n" "$LINENO" >&2' ERR
# Git installations run from a clean directory, not an arbitrary checkout.
cd "$TMP_DIR"

download() {
    curl --fail --silent --show-error --location --retry 3 "$1" --output "$2"
}

apt_install() {
    sudo apt-get install -y -- "$@"
}

apt_is_available() {
    local candidate
    candidate="$(apt-cache policy "$1" | awk '/Candidate:/ {print $2; exit}')"
    [[ -n "$candidate" && "$candidate" != '(none)' ]]
}

# Missing optional packages are reported, not silently discarded.
apt_install_available() {
    local package
    local -a available=()
    for package in "$@"; do
        if apt_is_available "$package"; then
            available+=("$package")
        else
            warn "No APT candidate for $package."
        fi
    done
    if (( ${#available[@]} )); then apt_install "${available[@]}"; fi
}

installed_deb() {
    [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)" == installed ]]
}

# Add vendor-specific, signed APT repositories. Avoid duplicating an existing
# source. Keys are scoped to their respective repository.
add_apt_repo() {
    local name="$1" key_url="$2" uri="$3" suite="$4" component="$5"
    local key="/etc/apt/keyrings/ubuntu-bootstrap-${name}.gpg"
    local source_file="/etc/apt/sources.list.d/ubuntu-bootstrap-${name}.sources"
    local source
    for source in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        if [[ -f "$source" ]] && grep -Fq "$uri" "$source"; then
            log "Using existing APT source for $name: $source"
            return
        fi
    done
    download "$key_url" "$TMP_DIR/${name}.key"
    gpg --batch --yes --dearmor -o "$TMP_DIR/${name}.gpg" "$TMP_DIR/${name}.key"
    sudo install -d -m 0755 /etc/apt/keyrings
    sudo install -m 0644 "$TMP_DIR/${name}.gpg" "$key"
    sudo tee "$source_file" >/dev/null <<EOF
Types: deb
URIs: $uri
Suites: $suite
Components: $component
Architectures: $ARCH
Signed-By: $key
EOF
}

snap_install() {
    local package="$1"
    shift
    if snap list "$package" >/dev/null 2>&1; then
        log "Snap already installed: $package"
    else
        sudo snap install "$package" "$@"
    fi
}

# Install or update from the official GitHub release. Only accept an asset
# with a SHA-256 digest published by GitHub; abort on mismatch/missing digest.
github_binary() {
    local repo="$1" pattern="$2" binary="$3"
    local release="$TMP_DIR/${binary}.json" asset url digest
    download "https://api.github.com/repos/$repo/releases/latest" "$release"
    asset="$(jq -ce --arg re "$pattern" '[.assets[] | select(.name | test($re))] | if length == 1 then .[0] else error("Expected exactly one release asset") end' "$release")"
    url="$(jq -er '.browser_download_url' <<<"$asset")"
    digest="$(jq -er '.digest // empty' <<<"$asset")"
    [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || die "No SHA-256 digest for $binary."
    [[ "$url" == "https://github.com/$repo/releases/download/"* ]] || die "Unexpected release URL for $binary."
    download "$url" "$TMP_DIR/$binary"
    printf '%s  %s\n' "${digest#sha256:}" "$TMP_DIR/$binary" | sha256sum --check
    sudo install -m 0755 "$TMP_DIR/$binary" "/usr/local/bin/$binary"
}

# Existing repositories are left untouched. Re-run does not overwrite local edits.
clone_once() {
    local url="$1" destination="$2"
    shift 2
    if [[ -d "$destination/.git" ]]; then
        log "Keeping existing checkout: $destination"
    elif [[ -e "$destination" ]]; then
        die "Cannot clone into existing path: $destination"
    else
        mkdir -p "$(dirname "$destination")"
        git clone --depth 1 "$@" "$url" "$destination"
    fi
}

log "Starting Ubuntu $VERSION_ID workstation setup (user: $(id -un))"
sudo -v

# 1. Ubuntu repositories and base system
sudo apt-get update
apt_install ca-certificates curl wget gnupg software-properties-common
sudo add-apt-repository --yes universe
sudo apt-get update
if (( WITH_UPGRADE )); then sudo apt-get upgrade -y; fi

# GNU sed/tar/which and pidof already come from Ubuntu's native packages.
# Ubuntu replaces Xcode command line tools with build-essential.
CLI_PACKAGES=(
    build-essential coreutils sed tar indent debianutils procps sysvinit-utils
    ack ansible ant git gh fzf hashcat highlight imagemagick john jq
    libtool libyaml-dev lynx make markdown maven netcat-openbsd
    nmap openssh-client pkg-config putty-tools libreadline-dev
    rbenv ruby ruby-build jruby rustc cargo
    speedtest-cli tree uncrustify vim wget yt-dlp zsh
    python3 python3-pip python3-venv python3-dev
    ipython3 python3-virtualenv virtualenv virtualenvwrapper pipx
    mysql-client redis-tools
    libssl-dev zlib1g-dev libffi-dev libgdbm-dev libncurses-dev
    libbz2-dev liblzma-dev unzip zip snapd
)
log "Installing command-line packages"
# Core dependencies are mandatory; compatibility/package variations in the
# remaining list are surfaced as warnings.
apt_install build-essential git curl jq python3 python3-venv zsh snapd
apt_install_available "${CLI_PACKAGES[@]}"

# 2. Vendor repositories
log "Configuring Temurin and Terraform"
add_apt_repo adoptium \
    https://packages.adoptium.net/artifactory/api/gpg/key/public \
    https://packages.adoptium.net/artifactory/deb "$CODENAME" main
add_apt_repo hashicorp \
    https://apt.releases.hashicorp.com/gpg \
    https://apt.releases.hashicorp.com "$CODENAME" main

if (( WITH_DOCKER )); then
    # Do not silently uninstall existing distribution packages or Podman.
    for package in docker.io docker-compose docker-compose-v2 docker-doc podman-docker containerd runc; do
        if installed_deb "$package"; then
            die "Docker CE conflicts with installed $package. Resolve manually, or rerun with --no-docker."
        fi
    done
    add_apt_repo docker \
        https://download.docker.com/linux/ubuntu/gpg \
        https://download.docker.com/linux/ubuntu "$CODENAME" stable
fi

if (( WITH_SERVICES )); then
    add_apt_repo grafana https://apt.grafana.com/gpg.key \
        https://apt.grafana.com stable main
fi

sudo apt-get update
apt_install "temurin-${JAVA_VERSION}-jdk" terraform

# 3. Docker Engine and Compose v2 (not Docker Desktop)
if (( WITH_DOCKER )); then
    log "Installing Docker Engine and Docker Compose"
    apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    if (( WITH_DOCKER_GROUP )); then
        warn "Docker group membership grants root-equivalent privileges; log out and back in."
        sudo usermod -aG docker "$(id -un)"
    fi
fi

# 4. Cloud, Kubernetes and developer CLI tools
log "Installing AWS CLI v2, kubectl, minikube, IAM authenticator and fx"
sudo snap wait system seed.loaded
snap_install aws-cli --channel=v2/stable --classic
# Canonical AWS snap normally exposes aws via an automatic alias.
if ! command -v aws >/dev/null 2>&1; then
    sudo snap alias aws-cli.aws aws
fi

KUBECTL_VERSION="${KUBECTL_VERSION:-}"
if [[ -z "$KUBECTL_VERSION" ]]; then
    download https://dl.k8s.io/release/stable.txt "$TMP_DIR/kubectl-stable.txt"
    KUBECTL_VERSION="$(cat "$TMP_DIR/kubectl-stable.txt")"
fi
[[ "$KUBECTL_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid kubectl version."
KUBECTL_URL="https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/$ARCH/kubectl"
download "$KUBECTL_URL" "$TMP_DIR/kubectl"
download "$KUBECTL_URL.sha256" "$TMP_DIR/kubectl.sha256"
printf '%s  %s\n' "$(cat "$TMP_DIR/kubectl.sha256")" "$TMP_DIR/kubectl" | sha256sum --check
sudo install -m 0755 "$TMP_DIR/kubectl" /usr/local/bin/kubectl

github_binary kubernetes/minikube '^minikube-linux-amd64$' minikube
github_binary kubernetes-sigs/aws-iam-authenticator '^aws-iam-authenticator_[0-9.]+_linux_amd64$' aws-iam-authenticator
github_binary antonmedv/fx '^fx_linux_amd64$' fx

# 5. Per-user language version managers and global npm tools
log "Installing jenv, NVM and ruby-install"
mkdir -p "$HOME/.local/bin" "$HOME/.config/ubuntu-bootstrap"
clone_once https://github.com/jenv/jenv.git "$HOME/.jenv"
clone_once https://github.com/nvm-sh/nvm.git "$HOME/.nvm" --branch "$NVM_VERSION"

# Register installed Temurin JDK with jenv (without changing system defaults).
JAVA_HOME_TEMURIN="/usr/lib/jvm/temurin-${JAVA_VERSION}-jdk-amd64"
if [[ -x "$JAVA_HOME_TEMURIN/bin/java" ]]; then
    mkdir -p "$HOME/.jenv/versions"
    JENV_SKIP=true "$HOME/.jenv/bin/jenv" add "$JAVA_HOME_TEMURIN"
else
    warn "Temurin JDK path differs; register it manually using jenv add."
fi

if ! command -v ruby-install >/dev/null 2>&1; then
    if apt_is_available ruby-install; then
        apt_install ruby-install
    else
        clone_once https://github.com/postmodern/ruby-install.git "$HOME/.local/share/ubuntu-bootstrap/ruby-install"
        make -C "$HOME/.local/share/ubuntu-bootstrap/ruby-install" install PREFIX="$HOME/.local"
    fi
fi

# NVM runs as the normal user. Avoid nounset and nonstandard IFS for NVM.
(
    set +u
    export NVM_DIR="$HOME/.nvm"
    # shellcheck disable=SC1091
    source "$NVM_DIR/nvm.sh"
    nvm install --lts
    # Keep an existing default alias if present.
    if [[ ! -e "$NVM_DIR/alias/default" ]]; then nvm alias default 'lts/*'; fi
    nvm use --lts
    npm install --global marked
    # Corepack manages the Yarn version per project (rather than Yarn Classic).
    if ! command -v corepack >/dev/null 2>&1; then npm install --global corepack; fi
    corepack enable
)

# Python tools are APT-managed; create project venvs or use pipx for other CLIs.
# Do NOT upgrade/install pip globally into Ubuntu's OS-managed Python.

# 6. Git configuration
log "Configuring Git (current identity is preserved unless explicitly supplied)"
if [[ -n "${GIT_NAME:-}" ]]; then git config --global user.name "$GIT_NAME"; fi
if [[ -n "${GIT_EMAIL:-}" ]]; then git config --global user.email "$GIT_EMAIL"; fi
if ! git config --global --get init.defaultBranch >/dev/null; then
    git config --global init.defaultBranch main
fi
if ! git config --get user.name >/dev/null || ! git config --get user.email >/dev/null; then
    warn "Git identity is incomplete. Set git config --global user.name and user.email."
fi

# 7. Oh My Zsh, Powerlevel10k and Zsh plugins
log "Installing Zsh configuration"
clone_once https://github.com/ohmyzsh/ohmyzsh.git "$HOME/.oh-my-zsh"
ZSH_CUSTOM_DIR="$HOME/.oh-my-zsh/custom"
clone_once https://github.com/romkatv/powerlevel10k.git "$ZSH_CUSTOM_DIR/themes/powerlevel10k"
clone_once https://github.com/zsh-users/zsh-autosuggestions.git "$ZSH_CUSTOM_DIR/plugins/zsh-autosuggestions"
clone_once https://github.com/zsh-users/zsh-completions.git "$ZSH_CUSTOM_DIR/plugins/zsh-completions"
clone_once https://github.com/zsh-users/zsh-syntax-highlighting.git "$ZSH_CUSTOM_DIR/plugins/zsh-syntax-highlighting"

# Write the bootstrap-managed fragment; do not overwrite existing shell files.
SHELL_FRAGMENT="$HOME/.config/ubuntu-bootstrap/env.sh"
cat > "$TMP_DIR/env.sh" <<'ENV'
# Managed by ubuntu_setup_script.sh
export PATH="$HOME/.local/bin:/snap/bin:$HOME/.jenv/bin:$PATH"

export NVM_DIR="$HOME/.nvm"
[ ! -s "$NVM_DIR/nvm.sh" ] || . "$NVM_DIR/nvm.sh"

if command -v jenv >/dev/null 2>&1; then
    eval "$(jenv init -)"
fi
if command -v rbenv >/dev/null 2>&1; then
    if [ -n "${ZSH_VERSION:-}" ]; then eval "$(rbenv init - zsh)"
    else eval "$(rbenv init - bash)"
    fi
fi

# Ubuntu's virtualenvwrapper is optional; use mkvirtualenv after loading it.
for _vw in /usr/share/virtualenvwrapper/virtualenvwrapper.sh /usr/bin/virtualenvwrapper.sh; do
    if [ -f "$_vw" ]; then
        export WORKON_HOME="${WORKON_HOME:-$HOME/.virtualenvs}"
        export VIRTUALENVWRAPPER_PYTHON=/usr/bin/python3
        . "$_vw"
        break
    fi
done
unset _vw
ENV
if [[ -f "$SHELL_FRAGMENT" ]] && ! cmp -s "$TMP_DIR/env.sh" "$SHELL_FRAGMENT"; then
    cp -p "$SHELL_FRAGMENT" "$SHELL_FRAGMENT.bak.$(date +%Y%m%d%H%M%S)"
fi
install -m 0644 "$TMP_DIR/env.sh" "$SHELL_FRAGMENT"

if [[ ! -e "$HOME/.zshrc" ]]; then
    cat > "$HOME/.zshrc" <<'ZSH_CONFIG'
# Oh My Zsh
export ZSH="$HOME/.oh-my-zsh"
ZSH_THEME="powerlevel10k/powerlevel10k"
plugins=(git zsh-autosuggestions zsh-syntax-highlighting)
fpath=("$ZSH/custom/plugins/zsh-completions/src" $fpath)
source "$ZSH/oh-my-zsh.sh"
[[ ! -f ~/.p10k.zsh ]] || source ~/.p10k.zsh
ZSH_CONFIG
else
    log "Keeping existing .zshrc and its theme/plugins."
fi

SOURCE_LINE='[ ! -f "$HOME/.config/ubuntu-bootstrap/env.sh" ] || . "$HOME/.config/ubuntu-bootstrap/env.sh"'
for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
    if ! grep -Fxq "$SOURCE_LINE" "$rc" 2>/dev/null; then
        if [[ -f "$rc" ]]; then cp -p "$rc" "$rc.bak.$(date +%Y%m%d%H%M%S)"; fi
        printf '\n# Ubuntu workstation bootstrap\n%s\n' "$SOURCE_LINE" >> "$rc"
    fi
done
if (( WITH_ZSH_DEFAULT )); then
    chsh -s "$(command -v zsh)"
fi

# Stage vendor packages in a root-owned, readable directory for APT's _apt sandbox.
# These initial vendor downloads are obtained over HTTPS, not a signed APT index.
install_vendor_deb() {
    local package="$1" url="$2" filename="$3"
    if installed_deb "$package"; then
        log "Package already installed: $package"
        return
    fi
    download "$url" "$TMP_DIR/$filename"
    ROOT_TMP_DIR="$(sudo mktemp -d /var/tmp/ubuntu-bootstrap.XXXXXXXX)"
    sudo chmod 0755 "$ROOT_TMP_DIR"
    sudo install -m 0644 "$TMP_DIR/$filename" "$ROOT_TMP_DIR/$filename"
    sudo apt-get install -y "$ROOT_TMP_DIR/$filename"
    sudo rm -f -- "$ROOT_TMP_DIR/$filename"
    sudo rmdir -- "$ROOT_TMP_DIR"
    ROOT_TMP_DIR=''
}

# 8. Desktop applications
if (( WITH_DESKTOP )); then
    log "Installing desktop applications"
    # Terminator replaces iTerm2, which is exclusive to macOS.
    apt_install_available terminator gimp vlc putty fonts-powerline
    snap_install firefox
    snap_install chromium
    snap_install android-studio --classic  # Snapcrafters package
    snap_install code --classic
    snap_install slack
    snap_install telegram-desktop

    # Direct vendor .deb packages. Already installed packages are not replaced.
    # Chrome's installer normally adds its own update repository.
    install_vendor_deb google-chrome-stable \
        https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb google-chrome.deb
    install_vendor_deb zoom https://zoom.us/client/latest/zoom_amd64.deb zoom.deb
fi

# 9. Optional server packages; apt may enable/start their services.
if (( WITH_SERVICES )); then
    log "Installing optional server services (MySQL, Redis, Memcached, Nginx, Grafana)"
    apt_install mysql-server redis-server memcached nginx grafana
    # Kafka is installed as an image, not run as an always-on server.
    sudo docker pull "apache/kafka:$KAFKA_TAG"
fi

# 10. Clean up APT cache; do not autoremove packages or delete user data.
log "Cleaning APT package cache"
sudo apt-get clean

log "Installation checks"
git --version
java -version
terraform version
kubectl version --client
minikube version
aws --version
if (( WITH_DOCKER )); then
    docker --version
    docker compose version
fi
printf '\nOpen a new terminal to initialize the shell and version managers.\n'
printf 'To try Zsh without changing the login shell: zsh\n'
printf 'To configure Powerlevel10k in Zsh: p10k configure\n'
if (( WITH_DOCKER )); then
    printf 'Docker test: sudo docker run --rm hello-world\n'
fi
if (( WITH_SERVICES )); then
    printf 'Local Kafka example: sudo docker run --rm -p 127.0.0.1:9092:9092 apache/kafka:%s\n' "$KAFKA_TAG"
fi
if (( ${#warnings[@]} )); then
    printf '\nCompleted with warnings:\n'
    printf ' - %s\n' "${warnings[@]}"
else
    printf '\nUbuntu bootstrapping done.\n'
fi
