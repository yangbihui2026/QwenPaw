#!/usr/bin/env bash
# ============================================================
# QwenPaw 一键部署脚本（Linux / macOS / WSL）
# ============================================================
# 功能：
#   1. 自动检测系统环境（OS / 架构 / Python / Docker / GPU / 端口）
#   2. 缺什么自动装什么
#   3. 支持 6 种部署模式：pip / uv / script / docker / docker-cn / source
#   4. 支持交互 / 自动（--auto）两种模式
#   5. 配置 systemd / launchd 实现开机自启
#   6. 健康检查 + 部署报告
#
# 用法：
#   ./deploy_qwenpaw.sh                                  # 交互模式
#   ./deploy_qwenpaw.sh --auto --mode docker             # 全自动，Docker 部署
#   ./deploy_qwenpaw.sh --mode pip --port 12000          # pip 部署，端口 12000
#   ./deploy_qwenpaw.sh --mode source --from-source      # 源码部署
#   ./deploy_qwenpaw.sh --help
#
# 系统要求：
#   - Linux (Ubuntu/Debian/CentOS/Fedora/Arch/Alpine) 或 macOS 或 WSL
#   - 至少 2GB 内存、5GB 磁盘
#   - 可选：NVIDIA GPU（用于本地模型推理）
#
# 许可证：Apache 2.0
# ============================================================

set -o pipefail
# 注：不用 set -e，避免单点失败导致整个脚本中断（让 deploy 报告错误更友好）

# ============================================================
# 常量与配置
# ============================================================
readonly VERSION="2.1.0"
readonly PROG_NAME="$(basename "$0")"
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly LOG_DIR="${HOME}/.qwenpaw-deploy"
readonly LOG_FILE="${LOG_DIR}/deploy-$(date +%Y%m%d-%H%M%S).log"
readonly STATE_FILE="${LOG_DIR}/state.json"

# 部署模式
readonly DEFAULT_MODE="auto"
readonly SUPPORTED_MODES=("pip" "uv" "script" "docker" "docker-cn" "source" "all")

# 镜像
readonly IMAGE_DOCKER_HUB="agentscope/qwenpaw:latest"
readonly IMAGE_ALIYUN="agentscope-registry.ap-southeast-1.cr.aliyuncs.com/agentscope/qwenpaw:latest"

# 默认配置
DEFAULT_PORT=12000
DEFAULT_CONTAINER_NAME="qwenpaw"
DEFAULT_APP_DIR="${HOME}/aipower"
QWENPAW_VERSION="2.0.1"

# 颜色
if [[ -t 1 ]]; then
    C_BLUE='\033[0;34m'; C_GREEN='\033[0;32m'; C_YELLOW='\033[0;33m'
    C_RED='\033[0;31m'; C_BOLD='\033[1m'; C_RESET='\033[0m'
else
    C_BLUE=''; C_GREEN=''; C_YELLOW=''; C_RED=''; C_BOLD=''; C_RESET=''
fi

# 全局变量
MODE=""
INTERACTIVE=true
PORT="${DEFAULT_PORT}"
CONTAINER_NAME="${DEFAULT_CONTAINER_NAME}"
APP_DIR="${DEFAULT_APP_DIR}"
CUSTOM_API_KEY=""
NO_SYSTEMD=false
NO_HEALTHCHECK=false
VERBOSE=false
SKIP_INSTALL=false
GIT_BRANCH="main"

# 推荐服务
declare -a MISSING_DEPS=()
declare -a TO_INSTALL=()

# ============================================================
# 工具函数
# ============================================================
mkdir -p "${LOG_DIR}"

log() {
    local level="$1"; shift
    local ts; ts="$(date '+%Y-%m-%d %H:%M:%S')"
    local color=""
    case "$level" in
        INFO)    color="${C_BLUE}"   ;;
        OK)      color="${C_GREEN}"  ;;
        WARN)    color="${C_YELLOW}" ;;
        ERROR)   color="${C_RED}"    ;;
        STEP)    color="${C_BOLD}${C_BLUE}" ;;
    esac
    echo -e "${color}[${ts}] ${level}${C_RESET}  $*" | tee -a "${LOG_FILE}"
}

step() {
    local n="$1"; shift
    echo -e "\n${C_BOLD}${C_BLUE}━━━ [${n}] $* ━━━${C_RESET}" | tee -a "${LOG_FILE}"
}

hint() {
    echo -e "${C_YELLOW}💡 $*${C_RESET}" | tee -a "${LOG_FILE}"
}

ok() {
    echo -e "${C_GREEN}✅ $*${C_RESET}" | tee -a "${LOG_FILE}"
}

warn() {
    echo -e "${C_YELLOW}⚠️  $*${C_RESET}" | tee -a "${LOG_FILE}"
}

err() {
    echo -e "${C_RED}❌ $*${C_RESET}" | tee -a "${LOG_FILE}"
}

die() {
    err "$*"
    echo "    详细日志: ${LOG_FILE}"
    exit 1
}

# 调用命令并捕获退出码（不中断）
safe_run() {
    "$@"
    return $?
}

# brew 不在 PATH 时尝试补齐（macOS Apple Silicon）
fix_brew_path() {
    if [[ "$(uname -s)" == "Darwin" ]]; then
        if ! command -v brew &>/dev/null; then
            if [[ -x /opt/homebrew/bin/brew ]]; then
                eval "$(/opt/homebrew/bin/brew shellenv)"
            elif [[ -x /usr/local/bin/brew ]]; then
                eval "$(/usr/local/bin/brew shellenv)"
            fi
        fi
    fi
}

# 需要 sudo 时包装
sudo_run() {
    if [[ $EUID -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

# 提前缓存 sudo 权限（避免多次输入密码）
cache_sudo() {
    if [[ $EUID -ne 0 ]]; then
        log INFO "正在缓存 sudo 权限..."
        sudo -v
        while true; do
            sleep 60
            sudo -v 2>/dev/null || break
        done &
        SUDO_KEEPALIVE_PID=$!
    fi
}

# 停止 sudo 缓存守护进程
stop_sudo_cache() {
    if [[ -n "${SUDO_KEEPALIVE_PID}" ]]; then
        kill "${SUDO_KEEPALIVE_PID}" 2>/dev/null || true
    fi
}

# 确认（仅在交互模式）
confirm() {
    local prompt="$1"
    local default="${2:-n}"
    if ! $INTERACTIVE; then
        return 0
    fi
    local yn
    if [[ "$default" == "y" ]]; then
        read -rp "$(echo -e "${C_YELLOW}${prompt} [Y/n]${C_RESET} ")" yn
        yn="${yn:-y}"
    else
        read -rp "$(echo -e "${C_YELLOW}${prompt} [y/N]${C_RESET} ")" yn
        yn="${yn:-n}"
    fi
    [[ "$yn" =~ ^[Yy]$ ]]
}

# ============================================================
# 环境检测
# ============================================================

detect_os() {
    local os_name
    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        . /etc/os-release
        os_name="${ID:-linux}"
    elif [[ -f /etc/redhat-release ]]; then
        os_name="rhel"
    elif [[ "$(uname -s)" == "Darwin" ]]; then
        os_name="macos"
    elif [[ "$(uname -s)" == "FreeBSD" ]]; then
        os_name="freebsd"
    else
        os_name="unknown"
    fi
    echo "$os_name"
}

detect_arch() {
    local arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64)   echo "x86_64" ;;
        aarch64|arm64)  echo "aarch64" ;;
        armv7l)         echo "armv7" ;;
        riscv64)        echo "riscv64" ;;
        *)              echo "$arch" ;;
    esac
}

is_wsl() {
    if [[ -f /proc/version ]]; then
        grep -qiE "microsoft|wsl" /proc/version 2>/dev/null
    else
        return 1
    fi
}

# 找包管理器
detect_pkg_mgr() {
    local cmd
    for cmd in apt-get dnf yum apk brew pacman zypper; do
        if command -v "$cmd" &>/dev/null; then
            echo "$cmd"
            return 0
        fi
    done
    echo "none"
    return 1
}

# Python 检测
detect_python() {
    if command -v python3 &>/dev/null; then
        local ver
        ver="$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null)"
        local ok
        ok="$(python3 -c 'import sys; print("1" if (3,11) <= sys.version_info[:2] < (3,14) else "0")' 2>/dev/null)"
        echo "python3|${ver}|${ok}"
    else
        echo "none|0|0"
    fi
}

# Docker 检测
detect_docker() {
    if command -v docker &>/dev/null; then
        if docker info &>/dev/null 2>&1; then
            echo "1|$(docker --version 2>&1 | awk '{print $3}' | tr -d ',')"
        else
            echo "0|installed-but-no-daemon"
        fi
    else
        echo "0|missing"
    fi
}

# uv 检测
detect_uv() {
    if command -v uv &>/dev/null; then
        echo "1|$(uv --version 2>&1 | awk '{print $2}')"
    elif [[ -x "${HOME}/.local/bin/uv" ]]; then
        echo "1|env"
    else
        echo "0|missing"
    fi
}

# Node 检测（源码部署需要）
detect_node() {
    if command -v node &>/dev/null; then
        local v
        v="$(node --version 2>/dev/null | tr -d 'v')"
        local major="${v%%.*}"
        if [[ "$major" -ge 18 ]]; then
            echo "1|${v}"
        else
            echo "0|${v}-too-old"
        fi
    else
        echo "0|missing"
    fi
}

# GPU 检测
detect_gpu() {
    if command -v nvidia-smi &>/dev/null; then
        if nvidia-smi -L &>/dev/null 2>&1; then
            local count
            count=$(nvidia-smi -L 2>/dev/null | wc -l | tr -d ' ')
            echo "nvidia|${count}"
        else
            echo "none|0"
        fi
    elif command -v rocm-smi &>/dev/null; then
        echo "amd|1"
    else
        echo "none|0"
    fi
}

# 端口检测
detect_port() {
    local port="$1"
    if command -v ss &>/dev/null; then
        if ss -tln | awk '{print $4}' | grep -qE ":${port}\$|:${port}\b"; then
            echo "1"
        else
            echo "0"
        fi
    elif command -v netstat &>/dev/null; then
        if netstat -tln 2>/dev/null | awk '{print $4}' | grep -qE ":${port}\$"; then
            echo "1"
        else
            echo "0"
        fi
    elif command -v lsof &>/dev/null; then
        if lsof -iTCP:"${port}" -sTCP:LISTEN &>/dev/null; then
            echo "1"
        else
            echo "0"
        fi
    else
        echo "0"
    fi
}

# 网络检测
detect_network() {
    local ok=0
    if curl -fsSL --max-time 5 -o /dev/null https://github.com 2>/dev/null; then
        ok=$((ok+1))
    fi
    if curl -fsSL --max-time 5 -o /dev/null https://pypi.org 2>/dev/null; then
        ok=$((ok+1))
    fi
    if curl -fsSL --max-time 5 -o /dev/null https://registry.hub.docker.com 2>/dev/null; then
        ok=$((ok+1))
    fi
    echo "$ok"
}

# ============================================================
# 环境检测主流程
# ============================================================
run_environment_check() {
    step "1/6" "环境检测中..."

    fix_brew_path

    # OS
    OS_NAME="$(detect_os)"
    OS_RAW="$(uname -s)"
    ARCH="$(detect_arch)"
    IS_WSL="false"
    is_wsl && IS_WSL="true"
    log INFO "操作系统: ${OS_NAME} (${OS_RAW}) ${IS_WSL:+/WSL}"
    log INFO "CPU 架构: ${ARCH}"

    # 包管理器
    PKG_MGR="$(detect_pkg_mgr)"
    log INFO "包管理器: ${PKG_MGR}"

    # Python
    PY_INFO="$(detect_python)"
    IFS='|' read -r PY_BIN PY_VER PY_OK <<< "${PY_INFO}"
    if [[ "${PY_OK}" == "1" ]]; then
        ok "Python: ${PY_VER} ✓"
    elif [[ "${PY_BIN}" == "python3" ]]; then
        warn "Python: ${PY_VER} (需 3.11-3.13，部分功能可能不可用)"
    else
        warn "Python: 未安装"
    fi

    # Docker
    DOCKER_INFO="$(detect_docker)"
    IFS='|' read -r DOCKER_OK DOCKER_VER <<< "${DOCKER_INFO}"
    if [[ "${DOCKER_OK}" == "1" ]]; then
        ok "Docker: ${DOCKER_VER} ✓"
    else
        log INFO "Docker: ${DOCKER_VER}"
    fi

    # uv
    UV_INFO="$(detect_uv)"
    IFS='|' read -r UV_OK UV_VER <<< "${UV_INFO}"
    if [[ "${UV_OK}" == "1" ]]; then
        ok "uv: ${UV_VER} ✓"
    else
        log INFO "uv: 未安装"
    fi

    # Node
    NODE_INFO="$(detect_node)"
    IFS='|' read -r NODE_OK NODE_VER <<< "${NODE_INFO}"
    if [[ "${NODE_OK}" == "1" ]]; then
        ok "Node.js: ${NODE_VER} ✓"
    else
        log INFO "Node.js: ${NODE_VER}"
    fi

    # GPU
    GPU_INFO="$(detect_gpu)"
    IFS='|' read -r GPU_TYPE GPU_COUNT <<< "${GPU_INFO}"
    if [[ "${GPU_TYPE}" != "none" ]]; then
        ok "GPU: ${GPU_TYPE} × ${GPU_COUNT}"
    else
        log INFO "GPU: 未检测到"
    fi

    # 网络
    NET_OK="$(detect_network)"
    log INFO "网络可达: GitHub/PyPI/Docker Hub 中 ${NET_OK}/3 个"

    # 端口
    if [[ "$(detect_port "${PORT}")" == "1" ]]; then
        warn "端口 ${PORT} 已被占用"
    else
        ok "端口 ${PORT} 可用"
    fi

    # 内存
    MEM_MB=$(free -m 2>/dev/null | awk '/Mem:/ {print $2}' || echo "0")
    if [[ "${MEM_MB}" -ge 2048 ]]; then
        ok "内存: $((MEM_MB/1024)) GB"
    else
        warn "内存: ${MEM_MB} MB（建议 ≥ 2GB）"
    fi

    # 磁盘
    DISK_GB=$(df -BG "${HOME}" 2>/dev/null | awk 'NR==2 {print $4}' | tr -d 'G' || echo "0")
    if [[ "${DISK_GB}" -ge 5 ]]; then
        ok "磁盘: ${DISK_GB} GB 可用"
    else
        warn "磁盘: ${DISK_GB} GB 可用（建议 ≥ 5GB）"
    fi

    # 写入状态
    cat > "${STATE_FILE}" << EOF
{
  "timestamp": "$(date -Iseconds)",
  "os": "${OS_NAME}",
  "arch": "${ARCH}",
  "pkg_mgr": "${PKG_MGR}",
  "python": "${PY_VER}",
  "python_ok": "${PY_OK}",
  "docker": "${DOCKER_OK}",
  "docker_ver": "${DOCKER_VER}",
  "uv": "${UV_OK}",
  "node": "${NODE_VER}",
  "node_ok": "${NODE_OK}",
  "gpu": "${GPU_TYPE}",
  "net_ok": "${NET_OK}",
  "port_${PORT}": "$(detect_port ${PORT})"
}
EOF

    log INFO "状态已写入: ${STATE_FILE}"
}

# ============================================================
# 依赖安装
# ============================================================
install_packages() {
    local pkgs=("$@")
    if [[ ${#pkgs[@]} -eq 0 ]]; then
        return 0
    fi
    log INFO "安装包: ${pkgs[*]}"
    case "${PKG_MGR}" in
        apt-get)
            sudo_run apt-get update -y -q && \
                sudo_run apt-get install -y -q "${pkgs[@]}"
            ;;
        dnf)
            sudo_run dnf install -y "${pkgs[@]}"
            ;;
        yum)
            sudo_run yum install -y "${pkgs[@]}"
            ;;
        apk)
            sudo_run apk add --no-cache "${pkgs[@]}"
            ;;
        brew)
            brew install "${pkgs[@]}"
            ;;
        pacman)
            sudo_run pacman -S --noconfirm "${pkgs[@]}"
            ;;
        zypper)
            sudo_run zypper install -y "${pkgs[@]}"
            ;;
        none)
            err "未识别包管理器，请手动安装: ${pkgs[*]}"
            return 1
            ;;
    esac
}

install_python() {
    if [[ "${PY_OK}" == "1" ]]; then
        return 0
    fi
    case "${PKG_MGR}" in
        apt-get)
            install_packages python3 python3-pip python3-venv
            ;;
        dnf|yum)
            install_packages python3 python3-pip
            ;;
        apk)
            install_packages python3 py3-pip
            ;;
        brew)
            install_packages python@3.11
            ;;
        pacman)
            install_packages python python-pip
            ;;
        *)
            err "请手动安装 Python 3.11-3.13"
            return 1
            ;;
    esac
}

install_docker() {
    if [[ "${DOCKER_OK}" == "1" ]]; then
        return 0
    fi
    hint "Docker 未安装，将尝试自动安装"
    if ! confirm "是否安装 Docker？"; then
        return 1
    fi
    case "${PKG_MGR}" in
        apt-get)
            install_packages docker.io docker-compose-plugin
            sudo_run systemctl enable --now docker
            sudo_run usermod -aG docker "${USER}"
            warn "新加入 docker 组的用户需重新登录生效"
            ;;
        dnf|yum)
            install_packages docker docker-compose-plugin
            sudo_run systemctl enable --now docker
            sudo_run usermod -aG docker "${USER}"
            ;;
        *)
            hint "请手动安装 Docker: https://docs.docker.com/engine/install/"
            return 1
            ;;
    esac
}

install_uv() {
    if [[ "${UV_OK}" == "1" ]]; then
        return 0
    fi
    case "${PKG_MGR}" in
        apt-get)
            install_packages pipx && pipx ensurepath
            ;;
        *)
            log INFO "通过官方安装脚本安装 uv..."
            curl -fsSL https://astral.sh/uv/install.sh | sh
            export PATH="${HOME}/.local/bin:${PATH}"
            ;;
    esac
}

install_node() {
    if [[ "${NODE_OK}" == "1" ]]; then
        return 0
    fi
    hint "未检测到 Node.js 18+（源码部署需要）"
    if ! confirm "是否安装 Node.js 20？"; then
        return 1
    fi
    case "${PKG_MGR}" in
        apt-get)
            # NodeSource 装 Node 20
            curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
            install_packages nodejs
            ;;
        dnf|yum)
            curl -fsSL https://rpm.nodesource.com/setup_20.x | sudo -E bash -
            install_packages nodejs
            ;;
        brew)
            install_packages node@20
            ;;
        *)
            err "未支持的包管理器，请手动安装 Node 18+"
            return 1
            ;;
    esac
}

install_base_deps() {
    step "2/6" "安装基础依赖..."
    install_packages curl git ca-certificates
    # ffmpeg 可选
    if ! command -v ffmpeg &>/dev/null; then
        case "${PKG_MGR}" in
            apt-get|dnf|yum|apk|brew|pacman)
                if confirm "是否安装 ffmpeg（用于多媒体处理）？"; then
                    install_packages ffmpeg
                fi
                ;;
        esac
    fi
}

# ============================================================
# 部署模式
# ============================================================
deploy_pip() {
    step "3/6" "使用 pip 模式部署..."
    install_python
    install_uv

    mkdir -p "${APP_DIR}"
    cd "${APP_DIR}"

    # 创建 venv
    if [[ ! -d "venv" ]]; then
        log INFO "创建 Python 虚拟环境..."
        python3 -m venv venv
    fi
    # shellcheck source=/dev/null
    source venv/bin/activate

    log INFO "升级 pip..."
    pip install -q --upgrade pip setuptools wheel

    log INFO "安装 qwenpaw==${QWENPAW_VERSION}..."
    pip install -q "qwenpaw==${QWENPAW_VERSION}"

    # 初始化
    if [[ ! -f "${HOME}/.qwenpaw/config.json" ]] && [[ ! -f "${APP_DIR}/config.json" ]]; then
        log INFO "初始化配置 qwenpaw init --defaults"
        qwenpaw init --defaults
    fi

    # 写 API Key
    if [[ -n "${CUSTOM_API_KEY}" ]]; then
        write_api_key "${CUSTOM_API_KEY}"
    fi

    ok "pip 模式部署完成"
}

deploy_uv() {
    step "3/6" "使用 uv 模式部署（推荐）..."
    install_python
    install_uv

    mkdir -p "${APP_DIR}"
    cd "${APP_DIR}"

    if [[ ! -f "pyproject.toml" ]] && [[ ! -d "venv" ]]; then
        log INFO "用 uv 创建项目..."
        uv venv --python 3.11
    fi

    log INFO "用 uv 安装 qwenpaw..."
    uv pip install "qwenpaw==${QWENPAW_VERSION}"

    if [[ ! -f "${HOME}/.qwenpaw/config.json" ]]; then
        uv run qwenpaw init --defaults
    fi

    if [[ -n "${CUSTOM_API_KEY}" ]]; then
        write_api_key "${CUSTOM_API_KEY}"
    fi

    ok "uv 模式部署完成"
}

deploy_script() {
    step "3/6" "使用官方一键脚本部署..."
    log INFO "下载官方安装脚本..."
    local script_url="https://qwenpaw.agentscope.io/install.sh"
    local tmp_script
    tmp_script="$(mktemp)"
    if ! curl -fsSL --max-time 30 "${script_url}" -o "${tmp_script}"; then
        err "下载安装脚本失败"
        return 1
    fi
    chmod +x "${tmp_script}"
    log INFO "运行安装脚本..."
    bash "${tmp_script}"
    rm -f "${tmp_script}"

    if [[ ! -f "${HOME}/.qwenpaw/config.json" ]] && command -v qwenpaw &>/dev/null; then
        qwenpaw init --defaults
    fi

    if [[ -n "${CUSTOM_API_KEY}" ]]; then
        write_api_key "${CUSTOM_API_KEY}"
    fi

    ok "官方脚本部署完成"
}

deploy_docker() {
    local image="$1"
    step "3/6" "使用 Docker 模式部署（镜像: ${image}）..."

    install_docker

    if [[ "${DOCKER_OK}" != "1" ]]; then
        err "Docker 不可用，无法部署"
        return 1
    fi

    # 端口冲突
    if [[ "$(detect_port "${PORT}")" == "1" ]]; then
        warn "端口 ${PORT} 被占用"
        if confirm "是否退出？请手动改 --port 重试"; then
            return 1
        fi
    fi

    # 拉镜像
    log INFO "拉取镜像 ${image}..."
    if ! docker pull "${image}"; then
        err "拉取镜像失败"
        hint "国内用户可使用 --mode docker-cn"
        return 1
    fi

    # 启动容器
    log INFO "启动容器 ${CONTAINER_NAME}..."
    docker rm -f "${CONTAINER_NAME}" 2>/dev/null || true

    local env_args=()
    if [[ -n "${CUSTOM_API_KEY}" ]]; then
        env_args+=(-e "DASHSCOPE_API_KEY=${CUSTOM_API_KEY}")
    fi

    docker run -d \
        --name "${CONTAINER_NAME}" \
        --restart unless-stopped \
        -p "${PORT}:8088" \
        -v qwenpaw-data:/app/working \
        -v qwenpaw-secrets:/app/working.secret \
        -v qwenpaw-backups:/app/working.backups \
        "${env_args[@]}" \
        "${image}"

    ok "Docker 部署完成"
}

deploy_source() {
    step "3/6" "使用源码模式部署（dev 模式）..."
    install_python
    install_node

    local repo_dir="${APP_DIR}/qwenpaw-src"
    if [[ ! -d "${repo_dir}/.git" ]]; then
        log INFO "克隆仓库..."
        mkdir -p "${APP_DIR}"
        git clone --branch "${GIT_BRANCH}" --depth 1 \
            https://github.com/agentscope-ai/QwenPaw.git "${repo_dir}"
    else
        log INFO "更新仓库..."
        (cd "${repo_dir}" && git pull)
    fi

    cd "${repo_dir}"

    # 构建前端
    if [[ ! -d "console/dist" ]]; then
        log INFO "安装前端依赖..."
        (cd console && npm ci)
        log INFO "构建前端..."
        (cd console && npm run build)
    fi

    mkdir -p src/qwenpaw/console
    cp -R console/dist/. src/qwenpaw/console/

    # 安装 Python 包
    log INFO "安装 Python 包（editable 模式）..."
    python3 -m venv venv
    # shellcheck source=/dev/null
    source venv/bin/activate
    pip install -q --upgrade pip
    pip install -q -e .

    ok "源码部署完成"
}

write_api_key() {
    local key="$1"
    if [[ -z "${key}" ]]; then
        return 0
    fi
    log INFO "写入 API Key 到 ~/.qwenpaw.secret/..."
    local secret_dir="${HOME}/.qwenpaw.secret"
    mkdir -p "${secret_dir}"
    cat > "${secret_dir}/.env" << EOF
DASHSCOPE_API_KEY=${key}
EOF
    chmod 600 "${secret_dir}/.env"
}

# ============================================================
# 持久化（systemd / launchd）
# ============================================================
setup_systemd() {
    if [[ "${NO_SYSTEMD}" == "true" ]]; then
        return 0
    fi
    if [[ "$(uname -s)" != "Linux" ]]; then
        return 0
    fi
    if ! command -v systemctl &>/dev/null; then
        return 0
    fi
    if [[ ! -f "${APP_DIR}/venv/bin/qwenpaw" ]]; then
        return 0
    fi

    step "4/6" "配置 systemd 自启动..."
    local svc="/etc/systemd/system/qwenpaw.service"
    local user
    user="$(whoami)"

    sudo_run tee "${svc}" > /dev/null << EOF
[Unit]
Description=QwenPaw Agent Platform
After=network.target

[Service]
Type=simple
User=${user}
WorkingDirectory=${APP_DIR}
ExecStart=${APP_DIR}/venv/bin/qwenpaw app
Restart=always
RestartSec=5
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
EOF

    sudo_run systemctl daemon-reload
    sudo_run systemctl enable qwenpaw
    sudo_run systemctl restart qwenpaw

    ok "systemd 服务已配置"
}

# ============================================================
# 健康检查
# ============================================================
health_check() {
    if [[ "${NO_HEALTHCHECK}" == "true" ]]; then
        return 0
    fi
    step "5/6" "健康检查..."
    local tries=0
    local max=15
    local code="000"
    local url="http://127.0.0.1:${PORT}/"

    while [[ ${tries} -lt ${max} ]]; do
        tries=$((tries+1))
        sleep 2
        code="$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "${url}" 2>/dev/null || echo "000")"
        if [[ "${code}" == "200" ]] || [[ "${code}" == "302" ]]; then
            ok "健康检查通过 (HTTP ${code}, ${tries} 次尝试)"
            return 0
        fi
        log INFO "等待服务启动... (${tries}/${max}, HTTP ${code})"
    done

    err "健康检查失败 (HTTP ${code})"
    hint "查看日志："
    hint "  - Docker: docker logs ${CONTAINER_NAME}"
    hint "  - pip:    cd ${APP_DIR} && source venv/bin/activate && qwenpaw app"
    hint "  - 完整日志：${LOG_FILE}"
    return 1
}

# ============================================================
# 最终报告
# ============================================================
print_report() {
    step "6/6" "部署完成！"

    local ip
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' || hostname)"

    echo ""
    echo -e "${C_BOLD}${C_GREEN}════════════════════════════════════════════════${C_RESET}"
    echo -e "${C_BOLD}  🎉 QwenPaw 部署完成！${C_RESET}"
    echo -e "${C_BOLD}${C_GREEN}════════════════════════════════════════════════${C_RESET}"
    echo ""
    echo -e "  ${C_BOLD}访问地址${C_RESET}：http://127.0.0.1:${PORT}"
    echo -e "  ${C_BOLD}远程访问${C_RESET}：http://${ip}:${PORT}"
    echo ""
    echo -e "  ${C_BOLD}部署模式${C_RESET}：${MODE}"
    echo -e "  ${C_BOLD}工作目录${C_RESET}：${APP_DIR}"
    if [[ "${MODE}" == "docker" || "${MODE}" == "docker-cn" ]]; then
        echo -e "  ${C_BOLD}容器名${C_RESET}：${CONTAINER_NAME}"
        echo ""
        echo -e "  ${C_BOLD}常用命令${C_RESET}："
        echo "    docker logs -f ${CONTAINER_NAME}      # 查看日志"
        echo "    docker restart ${CONTAINER_NAME}     # 重启"
        echo "    docker exec -it ${CONTAINER_NAME} bash  # 进入容器"
        echo "    docker rm -f ${CONTAINER_NAME}       # 卸载"
    fi
    echo ""
    echo -e "  ${C_BOLD}下一步${C_RESET}："
    echo "    1. 浏览器打开 http://127.0.0.1:${PORT}"
    echo "    2. 进入 Settings → Models 配置 LLM Provider"
    echo "    3. 选择模型，开始对话"
    echo ""
    echo -e "  ${C_BOLD}完整日志${C_RESET}：${LOG_FILE}"
    echo -e "${C_BOLD}${C_GREEN}════════════════════════════════════════════════${C_RESET}"
}

# ============================================================
# 参数解析
# ============================================================
usage() {
    cat << EOF
${PROG_NAME} v${VERSION} — QwenPaw 一键部署脚本

用法:
  ${PROG_NAME} [选项]

选项:
  --mode MODE          部署模式：pip | uv | script | docker | docker-cn | source | all
                       默认：自动选择（最简单：pip；如 Docker 已配：docker）
  --port PORT          服务端口（默认 12000）
  --container NAME     Docker 容器名（默认 qwenpaw）
  --app-dir DIR        工作目录（默认 ~/aipower）
  --api-key KEY        预填 DASHSCOPE_API_KEY
  --auto               全自动模式，跳过所有交互
  --no-systemd         不配置 systemd
  --no-healthcheck     跳过健康检查
  --version VERSION    指定 QwenPaw 版本（默认 ${QWENPAW_VERSION}）
  --branch BRANCH      源码部署的 Git 分支（默认 main）
  --verbose            详细输出
  --dry-run            只检测环境，不部署
  --help               显示帮助

示例:
  ${PROG_NAME}                                          # 交互模式
  ${PROG_NAME} --auto --mode docker                     # 全自动 Docker
  ${PROG_NAME} --mode pip --port 8088                   # pip 部署
  ${PROG_NAME} --mode source --from-source             # 源码部署
  ${PROG_NAME} --api-key sk-xxxxx --auto               # 预填 API Key

EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --mode)        MODE="$2"; shift 2 ;;
            --port)        PORT="$2"; shift 2 ;;
            --container)   CONTAINER_NAME="$2"; shift 2 ;;
            --app-dir)     APP_DIR="$2"; shift 2 ;;
            --api-key)     CUSTOM_API_KEY="$2"; shift 2 ;;
            --auto)        INTERACTIVE=false; shift ;;
            --no-systemd)  NO_SYSTEMD=true; shift ;;
            --no-healthcheck) NO_HEALTHCHECK=true; shift ;;
            --version)     QWENPAW_VERSION="$2"; shift 2 ;;
            --branch)      GIT_BRANCH="$2"; shift 2 ;;
            --verbose|-v)  VERBOSE=true; shift ;;
            --dry-run)     SKIP_INSTALL=true; shift ;;
            --help|-h)     usage; exit 0 ;;
            *)             err "未知参数: $1"; usage; exit 1 ;;
        esac
    done
}

# ============================================================
# 主流程
# ============================================================
main() {
    parse_args "$@"

    # 脚本退出时清理
    trap 'stop_sudo_cache' EXIT

    # 提前缓存 sudo 权限（避免多次输入密码）
    cache_sudo

    cat << EOF
${C_BOLD}${C_BLUE}
   ___                              ____            __
  / _ \_____  _____   ____  ____  / __ \__  ____ _/ /
 / ___/ _ \\/ __/ | / / / / __ \\/ /_/ / _ \\/ __ \`/ /
/ /__/  __/ /_ | |/ / /_/ / /_/ / _, _/  __/ /_/ /_/
\\___/\\___/\\__/  |___/\\__,_/_.___/_/ |_|\\___/\\__,_(_)
${C_RESET}
🚀 QwenPaw 一键部署 v${VERSION}
EOF
    log INFO "日志: ${LOG_FILE}"

    # 1. 环境检测
    run_environment_check

    # 2. 基础依赖
    if ! $SKIP_INSTALL; then
        install_base_deps
    fi

    # 3. 选择模式
    if [[ -z "${MODE}" ]]; then
        if $INTERACTIVE; then
            echo ""
            echo "请选择部署模式："
            echo "  1) pip      — pip install（最简单）"
            echo "  2) uv       — uv pip install（推荐，新式）"
            echo "  3) script   — 官方一键脚本"
            echo "  4) docker   — Docker 容器（已配 Docker 时）"
            echo "  5) docker-cn — Docker 阿里云镜像"
            echo "  6) source   — 源码部署（dev 模式）"
            echo "  7) all      — 全部（先 docker 再 pip）"
            read -rp "[1-7，默认 1] " choice
            choice="${choice:-1}"
            case "${choice}" in
                1) MODE="pip" ;;
                2) MODE="uv" ;;
                3) MODE="script" ;;
                4) MODE="docker" ;;
                5) MODE="docker-cn" ;;
                6) MODE="source" ;;
                7) MODE="all" ;;
                *) err "无效选择"; exit 1 ;;
            esac
        else
            # 自动模式：优先 Docker
            if [[ "${DOCKER_OK}" == "1" ]]; then
                MODE="docker"
            else
                MODE="pip"
            fi
        fi
    fi

    # 4. 部署
    case "${MODE}" in
        pip)         deploy_pip; setup_systemd ;;
        uv)          deploy_uv; setup_systemd ;;
        script)      deploy_script ;;
        docker)      deploy_docker "${IMAGE_DOCKER_HUB}" ;;
        docker-cn)   deploy_docker "${IMAGE_ALIYUN}" ;;
        source)      deploy_source; setup_systemd ;;
        all)
            deploy_docker "${IMAGE_DOCKER_HUB}" || true
            deploy_pip || true
            ;;
        *)
            err "未知模式: ${MODE}"
            exit 1
            ;;
    esac

    # 5. 健康检查
    health_check

    # 6. 报告
    print_report
}

main "$@"
