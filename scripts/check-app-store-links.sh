#!/bin/sh
# Stops an archive while a page or address the App Store version needs is missing. The app hides
# the row for an empty or malformed value, so nobody would notice until the app is out.
#
# Xcode runs this in the "Check App Store links" build phase, for archives only. The rules match
# AppConfiguration.httpsURL and AppConfiguration.emailAddress, or are stricter.
set -u

failed=0

# check <build setting> <what it is> <example> <pattern>
# The examples are refused, so pasting one in can't get an archive through.
check() {
  eval "value=\${$1:-}"
  # Not grep on its own: it reads line by line, and one good line would do.
  if [ -n "$value" ] && [ "$(printf '%s' "$value" | wc -l)" -eq 0 ] &&
     printf '%s\n' "$value" | LC_ALL=C grep -Eq "$4" &&
     ! printf '%s\n' "$value" | LC_ALL=C grep -Eiq '^(https://|[^/]*@)([^/?#@]*\.)?example\.com([:/?#]|$)'; then
    return
  fi
  if [ -z "$value" ]; then problem="is empty"; else problem="isn't valid"; fi
  echo "error: Can't archive: $2 $problem. Set $1 in the bingeable target's build settings (Release), for example $3"
  failed=1
}

https='^https://[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+(:[0-9]+)?([/?#][!-~]*)?$'
email='^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$'

check PRIVACY_POLICY_URL "the privacy policy address" "https://example.com/privacy" "$https"
check TERMS_OF_USE_URL "the terms of use address" "https://example.com/terms" "$https"
check SUPPORT_EMAIL "the support email" "help@example.com" "$email"

exit $failed
