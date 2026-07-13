#!/bin/bash
# Auto-start script for Docker services
# Location: /home/arkantu/workspace/scripts/autostart-services.sh
#
# ┌─────────────────────────────────────────────────────────────────┐
# │                    GESTIÓN DE STACKS                            │
# ├──────────────────────────┬──────────────────────────────────────┤
# │ ESTE SCRIPT              │ PORTAINER (arranca auto tras init)   │
# ├──────────────────────────┼──────────────────────────────────────┤
# │ Portainer                │ Security Stack (NPM, Authelia,       │
# │ Genomic Stack - Reev     │   Guacamole, CrowdSec)              │
# │ Genomic Stack - Exome    │ Oficina Web (OnlyOffice, Presenton) │
# ├──────────────────────────┴──────────────────────────────────────┤
# │ SWARM RPIs (no arrancan aquí)                                   │
# │   Immich · Home Assistant                                       │
# └─────────────────────────────────────────────────────────────────┘
#
# AÑADIR UN NUEVO STACK: añade una llamada start_service() al final
# de la sección "Stacks adicionales"

set -uo pipefail
# NOTA: NO usamos -e para que los health checks fallidos no aborte el script

# ── Colores ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# ── Configuración ─────────────────────────────────────────────────────────────
PRODUCCION="/home/arkantu/produccion"
LOG_FILE="/home/arkantu/.local/log/docker-autostart.log"

mkdir -p "$(dirname "$LOG_FILE")"

echo_status()  { echo -e "${BLUE}[$(date +'%Y-%m-%d %H:%M:%S')]${NC} $1"; }
echo_success() { echo -e "${GREEN}[$(date +'%Y-%m-%d %H:%M:%S')] ✅${NC} $1"; }
echo_warning() { echo -e "${YELLOW}[$(date +'%Y-%m-%d %H:%M:%S')] ⚠️${NC} $1"; }
echo_error()   { echo -e "${RED}[$(date +'%Y-%m-%d %H:%M:%S')] ❌${NC} $1"; }

# ── Esperar a que el daemon de Docker esté listo ──────────────────────────────
wait_for_docker() {
    echo_status "Waiting for Docker daemon..."
    local count=0
    while ! docker info > /dev/null 2>&1; do
        if [ $count -ge 30 ]; then
            echo_error "Docker daemon not ready after 30 seconds"
            return 1
        fi
        sleep 1
        ((count++))
    done
    echo_success "Docker daemon ready"
}

# ── Arrancar un stack con docker compose ─────────────────────────────────────
# Uso: start_service "Nombre" "/ruta/docker-compose.yml" "patron_containers"
start_service() {
    local service_name="$1"
    local compose_file="$2"
    local container_pattern="$3"

    echo_status "Starting $service_name..."

    if [ ! -f "$compose_file" ]; then
        echo_error "Compose file not found: $compose_file"
        return 1
    fi

    cd "$(dirname "$compose_file")"
    if docker compose -f "$(basename "$compose_file")" up -d; then
        echo_success "$service_name started"
        sleep 5
        local running
        running=$(docker ps --filter "status=running" --format "{{.Names}}" | grep -cE "$container_pattern" || true)
        if [ "$running" -gt 0 ]; then
            echo_success "$service_name: $running container(s) running"
        else
            echo_warning "$service_name containers may still be initializing"
        fi
    else
        echo_error "Failed to start $service_name"
        return 1
    fi
}

# ── Health check HTTP (no aborta el script si falla) ─────────────────────────
check_service_health() {
    local service_name="$1"
    local health_url="$2"
    local count=0

    echo_status "Health check: $service_name ($health_url)"
    while [ $count -lt 15 ]; do
        if curl -f -s --max-time 3 "$health_url" > /dev/null 2>&1; then
            echo_success "$service_name is healthy"
            return 0
        fi
        sleep 2
        ((count++))
    done
    echo_warning "$service_name health check timeout (may still be initializing)"
    return 0
}

# ─────────────────────────────────────────────────────────────────────────────
main() {
    echo_status "🚀 Docker services auto-start"
    echo_status "Timestamp : $(date)"
    echo_status "Hostname  : $(hostname)"
    echo_status "User      : $(whoami)"

    wait_for_docker || exit 1

    # ── 1. PORTAINER ────────────────────────────────────────────────────────
    # Portainer arranca primero y restaura automáticamente sus stacks:
    #   → Security Stack (NPM, Authelia, Authelia-Redis, Guacd, Guacamole, Guacamole-DB, CrowdSec)
    #   → Oficina Web Stack (OnlyOffice, Presenton)
    echo_status "📦 [1/3] Starting Portainer..."
    start_service "Portainer" \
                  "$PRODUCCION/portainer/docker-compose.yml" \
                  "portainer"

    echo_status "⏳ Waiting for Portainer to restore its managed stacks (15s)..."
    sleep 15

    # ── 2. GENOMIC STACK ────────────────────────────────────────────────────
    echo_status "🧬 [2/3] Starting Genomic Stack..."

    # Reev (plataforma de interpretación de variantes genómicas)
    start_service "Reev" \
                  "$PRODUCCION/genomic-stack/reev/docker-compose.yml" \
                  "reev-"

    # Exome Slicer (análisis de cobertura de exoma)
    start_service "Exome Slicer" \
                  "$PRODUCCION/genomic-stack/medical/exome-slicer/docker-compose.yml" \
                  "exome-slicer|exomeslicer"

    # ── 3. STACKS ADICIONALES ───────────────────────────────────────────────
    echo_status "🤖 [3/3] Starting AI Router Stack..."

    # LiteLLM Proxy Router (PC local + RPi 192.168.0.113)
    # start_service "LiteLLM Router" \
    #               "$PRODUCCION/litellm/docker-compose.yml" \
    #               "litellm"

    echo_status "🧠 Starting OpenVINO NPU Embeddings Server..."
    nohup python3 /home/arkantu/workspace/ia-services-stack/openvino-npu-embeddings.py > /home/arkantu/.local/log/npu-embeddings.log 2>&1 &
    echo_success "NPU Embeddings Server started in background (port 8283)"

    # Añade aquí otros stacks que gestiones fuera de Portainer:
    # start_service "Open WebUI" \
    #               "$PRODUCCION/open-webui/docker-compose.yml" \
    #               "open-webui|ollama"

    echo_status "🔍 Health checks..."
    check_service_health "Portainer"           "http://localhost:9000"
    check_service_health "Nginx Proxy Manager" "http://localhost:81"
    check_service_health "Reev"                "http://localhost:8200"
    check_service_health "LiteLLM Router"      "http://localhost:4000/health/liveliness"

    echo_status "📊 Container status:"
    docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}" | head -40

    echo_success "🎉 Auto-start completed!"
}

main 2>&1 | tee -a "$LOG_FILE"
