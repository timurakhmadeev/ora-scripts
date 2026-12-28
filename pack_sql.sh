#!/usr/bin/env bash
set -euo pipefail

OUT="${1:-extract_sql.sh}"

# Collect all *.sql files recursively (safe for spaces/special characters)
files=()
while IFS= read -r -d '' file; do
  files+=("$file")
done < <(find . -type f -name '*.sql' -print0)

if [ ${#files[@]} -eq 0 ]; then
  echo "No *.sql files found in the current directory or subdirectories." >&2
  exit 1
fi

cat <<'HEADER' > "$OUT"
#!/usr/bin/env bash
set -euo pipefail
base64 -d <<'ARCHIVE_EOF' | tar -xzf -
HEADER

printf '%s\0' "${files[@]}" | tar -czf - --null -T - | base64 >> "$OUT"

cat <<'FOOTER' >> "$OUT"
ARCHIVE_EOF
echo "Extracted SQL files successfully."
FOOTER

chmod +x "$OUT"
echo "Created self-extracting archive: $OUT (${#files[@]} files)"
