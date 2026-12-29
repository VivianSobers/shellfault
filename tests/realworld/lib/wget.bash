# shellcheck shell=bash
# A stand-in for wget that answers from fixture payloads and never reaches the network.
# .sf-payloads/urls holds one "PATTERN<TAB>FILE" line per URL, PATTERN a shell glob and FILE relative to
# .sf-payloads. Prints the path of the payload, or fails when no line matches.
__sf_payload() {
  local ws="${HOME%/.sf-home}" pat file
  [[ -f "$ws/.sf-payloads/urls" ]] || return 1
  while IFS=$'\t' read -r pat file; do
    [[ -n "$pat" ]] || continue
    # shellcheck disable=SC2254
    case "$1" in
      $pat) printf '%s\n' "$ws/.sf-payloads/$file"; return 0 ;;
    esac
  done < "$ws/.sf-payloads/urls"
  return 1
}

wget() {
  local url="" out="" a skip="" payload
  for a in "$@"; do
    if [[ -n "$skip" ]]; then
      [[ "$skip" = out ]] && out="$a"
      skip=""
      continue
    fi
    case "$a" in
      -O|--output-document) skip=out ;;
      -qO|-qO-) out="${a#-q}"; out="${out#O}"; [[ -z "$out" ]] && skip=out ;;
      --output-document=*) out="${a#--output-document=}" ;;
      --header|-U|--user-agent|-T|--timeout|-t|--tries|--ciphers|--secure-protocol) skip=skip ;;
      -*) ;;
      *) url="$a" ;;
    esac
  done
  if ! payload="$(__sf_payload "$url")"; then
    echo "wget: server returned error: HTTP/1.1 404 Not Found" >&2
    return 8
  fi
  if [[ -n "$out" ]] && [[ "$out" != "-" ]]; then
    command cp "$payload" "$out" || return 3
  else
    command cat "$payload"
  fi
}
