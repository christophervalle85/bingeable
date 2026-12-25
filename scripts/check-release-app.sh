#!/bin/sh
# Checks a built Release app for things made for development or testing.
# Usage: sh scripts/check-release-app.sh path/to/bingeable.app
#
# Xcode also runs it in the "Check the app's contents" build phase, for archives only. A file
# looked at here has to be listed as an input of that phase, or the build can't see it.
set -u

app="${1:?usage: check-release-app.sh path/to/bingeable.app}"
failed=0
fail() { echo "error: $1"; failed=1; }

# A check that can't read a file must not pass.
for file in bingeable Info.plist Assets.car GoogleService-Info.plist; do
  [ -r "$app/$file" ] || { echo "error: Can't check the app: $app/$file is missing or unreadable"; exit 1; }
done

plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$app/$1" 2>/dev/null; }

for file in pilot-catalog.json GoogleService-Info-Dev.plist GoogleService-Info-Prod.plist; do
  [ ! -e "$app/$file" ] || fail "$file is in the app. See EXCLUDED_SOURCE_FILE_NAMES in the Release build settings"
done

project=$(plist GoogleService-Info.plist PROJECT_ID)
case "$project" in
  "") fail "GoogleService-Info.plist names no Firebase project" ;;
  bingeable-b8e5e) fail "GoogleService-Info.plist is the development project's" ;;
esac

pictures=$(xcrun assetutil --info "$app/Assets.car")
case "$pictures" in
  *tmdb-credit-logo*) ;;
  *) fail "Couldn't list the pictures in Assets.car" ;;
esac
case "$pictures" in *'"sample-'*) fail "Sample show pictures are in Assets.car. They belong in SampleArtwork.xcassets" ;; esac

# Only finds texts of 16 characters or more: the compiler hides shorter ones inside the code. So
# give a new test switch a longer name.
LC_ALL=C grep -aq "GoogleService-Info" "$app/bingeable" || fail "Couldn't search the program"
for text in UI_TEST_ FIREBASE_CONFIG_NAME "Sample catalog" "TMDB API key"; do
  if LC_ALL=C grep -aq "$text" "$app/bingeable"; then
    fail "The program contains \"$text\". Put the code that uses it inside #if DEBUG"
  fi
done

# 1 is iPhone, 2 is iPad.
families=$(plist Info.plist UIDeviceFamily | tr -dc '0-9')
[ "$families" = 1 ] || fail "The app isn't iPhone only (UIDeviceFamily). See TARGETED_DEVICE_FAMILY"

[ $failed -eq 0 ] && echo "$app: nothing from development or testing found"
exit $failed
