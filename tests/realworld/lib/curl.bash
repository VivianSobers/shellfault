# shellcheck shell=bash
# A stand-in for curl that answers from fixture payloads and never reaches the network. It
# knows the options the targets use; an unknown URL fails like `curl --fail` on a 404.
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

curl() {
  local url="" out="" wfmt="" a skip="" payload
  for a in "$@"; do
    if [[ -n "$skip" ]]; then
      case "$skip" in
        out) out="$a" ;;
        w) wfmt="$a" ;;
      esac
      skip=""
      continue
    fi
    case "$a" in
      --help|-h) echo "Usage: curl [options...] <url>"
        echo " --proto <protocols> --tlsv1.2 --ciphers <list> --retry <num> --retry-connrefused"
        return 0 ;;
      -o|--output) skip=out ;;
      --output=*) out="${a#--output=}" ;;
      -w|--write-out) skip=w ;;
      -H|--header|-A|--user-agent|--retry|--retry-delay|--retry-max-time|--proto|--ciphers|-m|--max-time|\
      --connect-timeout|--speed-limit|--speed-time|-e|--referer|-u|--user|-X|--request|-C|--continue-at)
        skip=skip ;;
      -*) ;;
      *) url="$a" ;;
    esac
  done
  if ! payload="$(__sf_payload "$url")"; then
    echo "curl: (22) The requested URL returned error: 404" >&2
    return 22
  fi
  if [[ -n "$out" ]] && [[ "$out" != "-" ]]; then
    command cp "$payload" "$out" || return 23
  else
    command cat "$payload"
  fi
  if [[ -n "$wfmt" ]]; then
    wfmt="${wfmt//%\{http_code\}/200}"
    wfmt="${wfmt//%\{url_effective\}/$url}"
    printf '%b' "$wfmt"
  fi
}
