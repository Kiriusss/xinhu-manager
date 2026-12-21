# Shared by the app and the center smoke test. CI sets XINHU_TABLET explicitly.
if [[ -z "${XINHU_TABLET:-}" ]]; then
  XINHU_TABLET=0
  if sysctl -b kern.opd2515.telemetry >/dev/null 2>&1; then XINHU_TABLET=1; fi
fi
case "$XINHU_TABLET" in
  1) VARIANT_ARGS=(-D XINHU_TABLET) ;;
  0) VARIANT_ARGS=("$BUILD_ROOT/libxinhuinput.a") ;;
  *) echo 'XINHU_TABLET must be 0 or 1' >&2; exit 2 ;;
esac
