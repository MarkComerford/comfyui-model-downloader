#!/usr/bin/env bash
set -euo pipefail

MANIFEST_FILE="${1:-models.txt}"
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

echo "=== Syncing models to: $COMFY_DIR/models ==="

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

    # Build auth headers
    HEADER_ARGS=()
    if [[ "$url" =~ huggingface\.co ]] && [ -n "${HF_TOKEN:-}" ]; then
        HEADER_ARGS+=(--header="Authorization: Bearer $HF_TOKEN")
    elif [[ "$url" =~ civitai\.com ]] && [ -n "${CIVITAI_TOKEN:-}" ]; then
        HEADER_ARGS+=(--header="Authorization: Bearer $CIVITAI_TOKEN")
    fi

    # Aria2 base arguments
    # --content-disposition-default-utf8 gets real filename from Civitai/HF redirects
    ARIA_ARGS=(
        -c
        -x 16
        -s 16
        -k 1M
        --content-disposition-default-utf8=true
        --summary-interval=5
        -d "$TARGET_DIR"
    )

    if [ -n "$filename" ]; then
        ARIA_ARGS+=(-o "$filename")
        TARGET_PATH="$TARGET_DIR/$filename"
        if [ -f "$TARGET_PATH" ]; then
            echo "[Skip] Already exists: $TARGET_SUBDIR/$filename"
            continue
        fi
    fi

    echo "--> Downloading to $TARGET_SUBDIR/ from: $url"
    aria2c "${ARIA_ARGS[@]}" "${HEADER_ARGS[@]}" "$url"

done < "$MANIFEST_FILE"

echo "=== Model sync complete ==="