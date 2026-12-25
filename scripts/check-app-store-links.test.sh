#!/bin/sh
# Tests check-app-store-links.sh. Run: sh scripts/check-app-store-links.test.sh
script="$(dirname "$0")/check-app-store-links.sh"
failed=0

# expect <0 or 1> <policy> <terms> <email> [text the message must hold]
expect() {
  output=$(PRIVACY_POLICY_URL="$2" TERMS_OF_USE_URL="$3" SUPPORT_EMAIL="$4" sh "$script" 2>&1)
  status=$?
  case "$output" in *"${5:-}"*) named=1 ;; *) named=0 ;; esac
  if [ "$status" -ne "$1" ] || [ "$named" -ne 1 ]; then
    echo "FAILED: policy='$2' terms='$3' email='$4' gave $status: $output"
    failed=1
  fi
}

policy=https://shows.test/privacy
terms='https://www.shows.test/terms?lang=en#top'
email=first.last+tv@mail.shows.co.uk
two_lines="$policy
$policy"

expect 0 "$policy" "$terms" "$email"
expect 0 https://shows.test "https://shows.test:8443/terms" help@shows.test
expect 0 https://notexample.com "https://shows.test/example.com" help@notexample.com
expect 1 "" "$terms" "$email" "privacy policy address is empty"
expect 1 "$policy" "" "$email" "terms of use address is empty"
expect 1 "$policy" "$terms" "" "support email is empty"
control="https://shows.test/a$(printf '\001')b"
hard_space="https://shows.test/a$(printf '\302\240')b"
for bad in "http://shows.test" "https:" "https://" "https://shows" "https://user@shows.test" \
  "https://shows.test/a b" "shows.test" "$control" "$hard_space" "$two_lines" '$(PRIVACY_POLICY_URL)' \
  "https://example.com/privacy" "https://www.Example.com" "https://example.com:8443/terms"; do
  expect 1 "$bad" "$terms" "$email" "privacy policy address isn't valid"
  expect 1 "$policy" "$bad" "$email" "terms of use address isn't valid"
done
for bad in help help@shows "help @shows.test" "a@shows.test,b@shows.test" mailto:help@shows.test \
  help@example.com; do
  expect 1 "$policy" "$terms" "$bad" "support email isn't valid"
done
# Every problem is named at once.
[ "$(PRIVACY_POLICY_URL= TERMS_OF_USE_URL= SUPPORT_EMAIL= sh "$script" | grep -c '^error: ')" -eq 3 ] ||
  { echo "FAILED: three empty values should give three errors"; failed=1; }

[ $failed -eq 0 ] && echo "check-app-store-links: all passed"
exit $failed
