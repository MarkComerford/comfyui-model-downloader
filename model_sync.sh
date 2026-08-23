#!/usr/bin/env bash
set -euo pipefail

MANIFEST_FILE="${1:-}"
if [ -z "$MANIFEST_FILE" ]; then
    if [ -f "model_list.txt" ]; then
        MANIFEST_FILE="model_list.txt"
    elif [ -f "models.txt" ]; then
        MANIFEST_FILE="models.txt"
    else
        MANIFEST_FILE="model_list.txt"
    fi
fi

COMFY_DIR="${COMFY_DIR:-/workspace/ComfyUI}"

# Auto-detect ComfyUI path if not explicitly set
if [ ! -d "$COMFY_DIR" ]; then
    if [ -d "/workspace/runpod-slim/ComfyUI" ]; then
        COMFY_DIR="/workspace/runpod-slim/ComfyUI"
    fi
fi

if [ ! -f "$MANIFEST_FILE" ]; then
    echo "Error: Manifest file '$MANIFEST_FILE' not found."
    exit 1
fi

# Ensure aria2 is installed
if ! command -v aria2c &> /dev/null; then
    echo "Installing aria2..."
    apt-get update -qq && apt-get install -y -qq aria2 > /dev/null
fi

# -------------------------------------------------------------------------
# Check & configure Hugging Face Fast Transfer (High-performance Rust backend via hf_xet / hf_transfer)
# -------------------------------------------------------------------------
USE_HF_TRANSFER="${USE_HF_TRANSFER:-1}"
HF_TRANSFER_AVAILABLE=0
PY_CMD=""

if [ "$USE_HF_TRANSFER" = "1" ]; then
    if command -v python3 &> /dev/null; then
        PY_CMD="python3"
    elif command -v python &> /dev/null; then
        PY_CMD="python"
    fi

    if [ -n "$PY_CMD" ]; then
        # Ensure hf_xet / hf_transfer and huggingface_hub are installed
        if ! $PY_CMD -c "import huggingface_hub" &>/dev/null; then
            echo "Installing hf_xet and huggingface_hub for high-performance HF downloads..."
            pip install -q -U "huggingface_hub[cli,hf_xet]" hf_xet > /dev/null 2>&1 || true
        fi

        if $PY_CMD -c "import huggingface_hub" &>/dev/null; then
            HF_TRANSFER_AVAILABLE=1
            export HF_XET_HIGH_PERFORMANCE=1
            echo "=== Hugging Face Fast Transfer (High Performance) is ACTIVE ==="
        else
            echo "=== Note: Hugging Face hub library not available; using optimized aria2c for HF ==="
        fi
    fi
fi

download_hf_fast() {
    local repo_id="$1"
    local remote_path="$2"
    local revision="$3"
    local target_dir="$4"
    local dest_filename="$5"

    $PY_CMD - << 'EOF' "$repo_id" "$remote_path" "$revision" "$target_dir" "$dest_filename"
import os
import sys
import warnings

# Suppress legacy deprecation notice if older hub or environment flags are present
warnings.filterwarnings("ignore", category=FutureWarning)
os.environ["HF_XET_HIGH_PERFORMANCE"] = "1"

from huggingface_hub import hf_hub_download

repo_id = sys.argv[1]
remote_path = sys.argv[2]
revision = sys.argv[3]
target_dir = sys.argv[4]
target_filename = sys.argv[5] if len(sys.argv) > 5 and sys.argv[5] else os.path.basename(remote_path)
token = os.environ.get("HF_TOKEN") or None

os.makedirs(target_dir, exist_ok=True)

downloaded_file = hf_hub_download(
    repo_id=repo_id,
    filename=remote_path,
    revision=revision,
    token=token,
    local_dir=target_dir,
)

final_path = os.path.join(target_dir, target_filename)
if os.path.abspath(downloaded_file) != os.path.abspath(final_path):
    if os.path.exists(final_path):
        os.remove(final_path)
    os.replace(downloaded_file, final_path)
    parent = os.path.dirname(downloaded_file)
    while parent and os.path.abspath(parent) != os.path.abspath(target_dir):
        try:
            os.rmdir(parent)
            parent = os.path.dirname(parent)
        except OSError:
            break
EOF
}

echo "=== Syncing models to: $COMFY_DIR/models ==="
echo "=== Using manifest: $MANIFEST_FILE ==="

# Check file allocation support (falloc is fastest on ext4/XFS, fallback to none for unsupported network FS)
ALLOCATION_METHOD="falloc"
if ! aria2c --file-allocation=falloc --dry-run=true http://localhost >/dev/null 2>&1; then
    ALLOCATION_METHOD="none"
fi

FAILED_DOWNLOADS=()
SUCCESSFUL_COUNT=0
SKIPPED_COUNT=0

while IFS='|' read -r model_type url filename || [ -n "$model_type" ]; do
    # Strip Windows carriage returns (\r) and trim whitespace
    model_type="$(echo "${model_type}" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    url="$(echo "${url}" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    filename="$(echo "${filename:-}" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

    # Skip comments and empty lines
    [[ -z "$model_type" || "$model_type" =~ ^# ]] && continue

    # Exact mapping to ComfyUI subdirectories
    case "$model_type" in
        checkpoint|checkpoints)                   TARGET_SUBDIR="checkpoints" ;;
        lora|loras)                               TARGET_SUBDIR="loras" ;;
        vae)                                      TARGET_SUBDIR="vae" ;;
        vae_approx)                               TARGET_SUBDIR="vae_approx" ;;
        unet)                                     TARGET_SUBDIR="unet" ;;
        diffusion_model|diffusion_models)          TARGET_SUBDIR="diffusion_models" ;;
        clip|text_encoders)                       TARGET_SUBDIR="clip" ;;
        controlnet)                               TARGET_SUBDIR="controlnet" ;;
        upscale|upscaler|upscale_models)          TARGET_SUBDIR="upscale_models" ;;
        embeddings|embedding)                     TARGET_SUBDIR="embeddings" ;;
        *)                                        TARGET_SUBDIR="$model_type" ;;
    esac

    TARGET_DIR="$COMFY_DIR/models/$TARGET_SUBDIR"
    mkdir -p "$TARGET_DIR"

    # Check if target file already exists
    if [ -n "$filename" ]; then
        TARGET_PATH="$TARGET_DIR/$filename"
        if [ -f "$TARGET_PATH" ]; then
            echo "[Skip] Already exists: $TARGET_SUBDIR/$filename"
            SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
            continue
        fi
    fi

    # -------------------------------------------------------------------------
    # Path A: Fast Hugging Face Transfer (Rust Multi-thread)
    # -------------------------------------------------------------------------
    DOWNLOADED_VIA_HF=0
    if [ "$HF_TRANSFER_AVAILABLE" = "1" ] && [[ "$url" =~ ^https?://(www\.)?(huggingface\.co|hf\.co)/(.+)/(resolve|raw|blob)/([^/]+)/(.+)$ ]]; then
        HF_REPO="${BASH_REMATCH[3]}"
        HF_REV="${BASH_REMATCH[5]}"
        HF_PATH="${BASH_REMATCH[6]}"
        HF_PATH="${HF_PATH%%\?*}"
        TARGET_NAME="${filename:-$(basename "$HF_PATH")}"

        echo "--> [HF-FastTransfer] Downloading $HF_REPO/$HF_PATH (rev: $HF_REV) -> $TARGET_SUBDIR/$TARGET_NAME"
        if download_hf_fast "$HF_REPO" "$HF_PATH" "$HF_REV" "$TARGET_DIR" "$TARGET_NAME"; then
            DOWNLOADED_VIA_HF=1
            SUCCESSFUL_COUNT=$((SUCCESSFUL_COUNT + 1))
        else
            echo "[Warning] HF fast transfer failed, falling back to aria2c..."
        fi
    fi

    # -------------------------------------------------------------------------
    # Path B: Optimized Aria2 (Civitai, Mirrored / Fallback Downloads)
    # -------------------------------------------------------------------------
    if [ "$DOWNLOADED_VIA_HF" = "0" ]; then
        HEADER_ARGS=()
        DOWNLOAD_URL="$url"

        if [[ "$DOWNLOAD_URL" =~ huggingface\.co|hf\.co ]] && [ -n "${HF_TOKEN:-}" ]; then
            HEADER_ARGS+=(--header="Authorization: Bearer $HF_TOKEN")
        elif [[ "$DOWNLOAD_URL" =~ civitai\.(com|red) ]] && [ -n "${CIVITAI_TOKEN:-}" ]; then
            # NOTE: Do NOT pass Authorization header to aria2 for Civitai!
            # aria2 forwards Authorization headers across 307 redirects to Cloudflare R2 / AWS S3 presigned URLs,
            # which causes R2 to reject the request with HTTP 400 Bad Request (conflicting authentication).
            # Passing ?token= in the query string is the supported Civitai method and works seamlessly with R2.
            if [[ ! "$DOWNLOAD_URL" =~ token= ]]; then
                if [[ "$DOWNLOAD_URL" == *\?* ]]; then
                    DOWNLOAD_URL="${DOWNLOAD_URL}&token=${CIVITAI_TOKEN}"
                else
                    DOWNLOAD_URL="${DOWNLOAD_URL}?token=${CIVITAI_TOKEN}"
                fi
            fi
        fi

        # High-performance Aria2 arguments optimized for RunPod cloud storage & high-bandwidth connections
        ARIA_ARGS=(
            -c
            -x 16
            -s 16
            -k 10M
            --file-allocation="$ALLOCATION_METHOD"
            --disk-cache=128M
            --optimize-concurrent-downloads=true
            --max-tries=5
            --retry-wait=2
            --timeout=30
            --connect-timeout=15
            --auto-file-renaming=false
            --allow-overwrite=true
            --content-disposition-default-utf8=true
            --summary-interval=5
            -d "$TARGET_DIR"
        )

        if [ -n "$filename" ]; then
            ARIA_ARGS+=(-o "$filename")
        fi

        echo "--> [Aria2c] Downloading to $TARGET_SUBDIR/ from: $DOWNLOAD_URL"
        if aria2c "${ARIA_ARGS[@]}" "${HEADER_ARGS[@]}" "$DOWNLOAD_URL"; then
            SUCCESSFUL_COUNT=$((SUCCESSFUL_COUNT + 1))
        else
            echo "❌ [Error] Failed to download: ${filename:-$DOWNLOAD_URL}"
            FAILED_DOWNLOADS+=("${model_type} | ${url} | ${filename:-unknown}")
        fi
    fi

done < "$MANIFEST_FILE"

echo ""
echo "========================================="
echo "            SYNC SUMMARY"
echo "========================================="
echo " Successfully downloaded : $SUCCESSFUL_COUNT"
echo " Already existed (skip)  : $SKIPPED_COUNT"
echo " Failed downloads        : ${#FAILED_DOWNLOADS[@]}"

if [ ${#FAILED_DOWNLOADS[@]} -gt 0 ]; then
    echo ""
    echo "The following model(s) failed to download:"
    for failed_item in "${FAILED_DOWNLOADS[@]}"; do
        echo "  ❌ $failed_item"
    done
    echo "========================================="
    exit 1
else
    echo "========================================="
    echo "All models synced successfully!"
fi