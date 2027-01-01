#!/usr/bin/env bash
set -euo pipefail

MODELS_ROOT="$HOME/Library/Application Support/local.justdaber.JustDaber/Models"
mkdir -p "$MODELS_ROOT/ivrit-turbo-f16" \
         "$MODELS_ROOT/whisper-turbo-f16" \
         "$MODELS_ROOT/whisper-turbo-q8" \
         "$MODELS_ROOT/zipformer2-he-sherpa-int8"

verify_sha256() {
  local file="$1"
  local expected="$2"
  local actual
  actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  if [ "$actual" != "$expected" ]; then
    echo "SHA-256 mismatch for $file: expected $expected, got $actual" >&2
    return 1
  fi
}

install_or_download() {
  local dest="$1"
  local expected_sha="$2"
  local url="$3"

  if [ -f "$dest" ] && verify_sha256 "$dest" "$expected_sha" 2>/dev/null; then
    echo "[OK] Already verified: $dest"
    return 0
  fi

  echo "[DOWNLOAD] Fetching $url -> $dest.partial"
  rm -f "$dest.partial"
  curl -L --fail --retry 3 -o "$dest.partial" "$url"
  verify_sha256 "$dest.partial" "$expected_sha"
  mv -f "$dest.partial" "$dest"
  echo "[OK] Downloaded & verified: $dest"
}

# 1. Hebrew Whisper Large v3 Turbo (ivrit.ai GGML)
install_or_download \
  "$MODELS_ROOT/ivrit-turbo-f16/ggml-model.bin" \
  "c8090411113357097bfafc2b8e228ec1639fa7f5fe4ecb5d054ac0ccef8641b1" \
  "https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml/resolve/main/ggml-model.bin"

# 2. Multilingual Whisper Large v3 Turbo F16 (RU / EN / Mixed full precision)
install_or_download \
  "$MODELS_ROOT/whisper-turbo-f16/ggml-large-v3-turbo.bin" \
  "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69" \
  "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin"

# 3. Multilingual Whisper Large v3 Turbo Q8_0 (874MB fast multilingual baseline)
install_or_download \
  "$MODELS_ROOT/whisper-turbo-q8/ggml-large-v3-turbo-q8_0.bin" \
  "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1" \
  "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q8_0.bin"

# 4. Streaming Hebrew Zipformer2 66M INT8 (sherpa-onnx)
API_JSON="$(curl -sSL --fail "https://huggingface.co/api/models/ivrit-ai/zipformer2-66m-streaming-he/tree/main/sherpa-onnx")"
export API_JSON
python3 - <<'PY'
import hashlib, json, os, subprocess

models_root = os.path.expanduser("~/Library/Application Support/local.justdaber.JustDaber/Models/zipformer2-he-sherpa-int8")
entries = json.loads(os.environ["API_JSON"])

manifest = {}
for item in entries:
    rel_path = item["path"]
    fname = os.path.basename(rel_path)
    expected_sha = item.get("lfs", {}).get("oid")
    expected_size = item["size"]
    dest = os.path.join(models_root, fname)
    partial = dest + ".partial"
    dl_url = f"https://huggingface.co/ivrit-ai/zipformer2-66m-streaming-he/resolve/main/{rel_path}"

    def check(path):
        if not os.path.exists(path) or os.path.getsize(path) != expected_size:
            return None
        h = hashlib.sha256()
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                h.update(chunk)
        digest = h.hexdigest()
        if expected_sha and digest != expected_sha:
            return None
        return digest

    digest = check(dest)
    if not digest:
        print(f"[DOWNLOAD] Fetching {dl_url}")
        subprocess.run(["/usr/bin/curl", "-L", "--fail", "--retry", "3", "-o", partial, dl_url], check=True)
        digest = check(partial)
        if not digest:
            raise RuntimeError(f"Integrity verification failed for {fname}")
        os.replace(partial, dest)
    print(f"[OK] {fname} ({expected_size} bytes, sha256={digest})")
    manifest[fname] = {"size": expected_size, "sha256": digest}

with open(os.path.join(models_root, "manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)
PY

echo "=== All models provisioned and verified ==="
ls -lh "$MODELS_ROOT"/*
