#!/usr/bin/env bash
# Live journey through the real chain: browser -> Traefik -> channel-web BFF -> API gateway ->
# otp-service and onboarding-service. Acts like a browser (cookie jar, CSRF header). Reads the code
# from otp-service's test hook (dev only) through a port-forward, as a tester reads the simulated phone.
# CP-01: after the customer accepts, the same application id must end exactly as the platform's
# contracts/testdata/personas.yaml says for `approve`, checked by the platform's scripts/gate-lib.sh:
# internal status from the ops API, billable bureau enquiries, accounts opened, card-operations
# hand-off. Needs the platform checkout (PLATFORM_DIR, default ../card-onboarding-platform);
# PERSONAS_FILE overrides the expected outcomes, as for the platform's own gate.
set -uo pipefail
ENV="${1:-dev}"
WEB="${WEB_URL:-https://web.$ENV.localtest.me}"
CA="${CA_CERT:-$HOME/.cards-pilot/cards-local-ca.crt}"
CURL_TLS=(); [ -f "$CA" ] && CURL_TLS=(--cacert "$CA")
JAR=$(mktemp); trap 'rm -f "$JAR"; kill $PF 2>/dev/null' EXIT
MOBILE="9$(printf '%09d' $((RANDOM * 30000 + RANDOM)))"
PAN="ABCPJ$(printf '%04d' $((RANDOM % 10000)))Q"
FAILED=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1 ($3)"; else echo "FAIL  $1: expected $2, got $3"; FAILED=1; fi; }
xsrf() { awk '$6=="XSRF-TOKEN"{print $7}' "$JAR" | tail -1; }
req() {  # method path [json] -> prints body, then status on the last line
  local m=$1 p=$2 d=${3:-}
  if [ -n "$d" ]; then curl -s "${CURL_TLS[@]}" -b "$JAR" -c "$JAR" -X "$m" "$WEB$p" -H "X-XSRF-TOKEN: $(xsrf)" -H 'Content-Type: application/json' \
      ${IFMATCH:+-H "If-Match: $IFMATCH"} -d "$d" -w '\n%{http_code}'
  else curl -s "${CURL_TLS[@]}" -b "$JAR" -c "$JAR" -X "$m" "$WEB$p" -H "X-XSRF-TOKEN: $(xsrf)" -w '\n%{http_code}'; fi
}
code() { tail -1 <<<"$1"; }
field() { sed '$d' <<<"$1" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d$2)" 2>/dev/null; }

kubectl -n "comms-$ENV" port-forward svc/otp-service 18092:8080 >/dev/null 2>&1 & PF=$!
kubectl -n "cards-$ENV" port-forward svc/bank-simulators 18093:8081 >/dev/null 2>&1 & PF="$PF $!"
kubectl -n "cards-$ENV" port-forward svc/onboarding-service 18094:8080 >/dev/null 2>&1 & PF="$PF $!"
PLATFORM="${PLATFORM_DIR:-$(cd "$(dirname "$0")/../.." && pwd)/card-onboarding-platform}"
sleep 2
# Persona pin (P01, approval): the bureau simulator answers HIGH_VALUE for this PAN.
PAN_HASH=$(printf '%s' "$PAN" | shasum -a 256 | cut -d' ' -f1)
curl -s -o /dev/null -X POST "http://127.0.0.1:18093/api/v1/bureau/admin/scenarios/$PAN_HASH?scenario=HIGH_VALUE"

R=$(req GET /bff/session); check "the session starts anonymous" 200 "$(code "$R")"
check "the page is served" 200 "$(curl -s "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' "$WEB/")"
check "plain HTTP redirects to HTTPS" 301 "$(curl -s -o /dev/null -w '%{http_code}' "http://web.$ENV.localtest.me/")"
R=$(req POST /bff/auth/otp/send "{\"mobile\":\"$MOBILE\"}"); check "a code is sent through the gateway" 202 "$(code "$R")"
# Netscape jar: field 4 is "secure". Behind TLS the session cookie is __Host- and Secure.
check "the session cookie is __Host- and Secure" yes "$(awk '$6=="__Host-WEB_SESSION" && $4=="TRUE"{f=1} END{print f?"yes":"no"}' "$JAR" 2>/dev/null; [ -z "${CURL_TLS[*]}" ] && true)"
OTP=$(curl -s "http://127.0.0.1:18092/sim-admin/v1/test/last-code?msisdn=%2B91$MOBILE" | python3 -c 'import sys,json; print(json.load(sys.stdin)["code"])')
R=$(req POST /bff/auth/otp/verify '{"code":"000000"}'); [ "$OTP" = 000000 ] || check "a wrong code is refused" 422 "$(code "$R")"
R=$(req POST /bff/auth/otp/verify "{\"code\":\"$OTP\"}"); check "the right code signs the customer in" 200 "$(code "$R")"
R=$(req POST /bff/drafts '{"noticeVersion":"PN-2026.1","locale":"en-IN","purposes":{"PROCESSING":true,"BUREAU_CHECK":true,"MARKETING":false}}')
check "the consents start a draft" 201 "$(code "$R")"
V=$(field "$R" "['rowVersion']")
for s in "about-you|{\"fullName\":\"Journey Test\",\"pan\":\"$PAN\",\"dateOfBirth\":\"1990-04-12\",\"email\":\"journey@example.com\"}" \
         'address|{"addressLine1":"12 Residency Road","city":"Bengaluru","state":"Karnataka","pincode":"560025"}' \
         'work|{"employmentType":"SALARIED","employerName":"Acme Logistics","monthlyIncome":"150000","monthlyObligation":"20000"}' \
         'card|{"cardType":"GOLD","kfsAcknowledged":true}'; do
  IFMATCH=$V R=$(req PUT "/bff/drafts/current/sections/${s%%|*}" "${s#*|}")
  check "section ${s%%|*} is saved" 200 "$(code "$R")"; V=$(field "$R" "['rowVersion']")
done
R=$(req POST /bff/drafts/current/submission); check "the application is submitted through the gateway" 202 "$(code "$R")"
APP_ID=$(field "$R" "['applicationId']"); echo "      reference $(field "$R" "['applicationRef']")"
poll() { STATUS=""; for wait in 3 5 10 30; do
  sleep "$wait"; R=$(req GET "/bff/applications/$APP_ID/status"); STATUS=$(field "$R" "['customerStatus']")
  case "$STATUS" in APPROVED|DECLINED|UNDER_REVIEW|CLOSED|OFFER_READY) break ;; esac
done; }
poll
check "the approved persona gets an offer to accept (W10.04)" OFFER_READY "$STATUS"
OFFER_ID=$(field "$R" "['offer']['offerId']"); TERMS=$(field "$R" "['offer']['termsHash']")
echo "      offer: limit $(field "$R" "['offer']['creditLimit']"), annual fee $(field "$R" "['offer']['annualFee']")"
ANSWER="{\"decision\":\"ACCEPT\",\"offerId\":\"$OFFER_ID\",\"termsHash\":\"$TERMS\"}"
R=$(req POST "/bff/applications/$APP_ID/offer" "$ANSWER"); check "an answer without a fresh code is refused" 403 "$(code "$R")"
R=$(req POST /bff/auth/step-up/send); check "a step-up code is sent" 202 "$(code "$R")"
OTP=$(curl -s "http://127.0.0.1:18092/sim-admin/v1/test/last-code?msisdn=%2B91$MOBILE" | python3 -c 'import sys,json; print(json.load(sys.stdin)["code"])')
R=$(req POST /bff/auth/step-up/verify "{\"code\":\"$OTP\"}"); check "the step-up code is verified" 200 "$(code "$R")"
R=$(req POST "/bff/applications/$APP_ID/offer" "$ANSWER"); check "the customer accepts the exact offer" 200 "$(code "$R")"
poll
check "the accepted offer is booked" APPROVED "$STATUS"
echo "      customer status: $STATUS"

# The customer status APPROVED also covers CORE_BANKING_COMPLETED and LEGACY_MIRROR_FAILED, so the
# internal facts are checked for this same application id.
APP=http://127.0.0.1:18094 MOCK=http://127.0.0.1:18093
OPS=$(SCRIPTED=1 bash "$PLATFORM/scripts/token.sh" "$ENV" ops.l1)
# shellcheck source=/dev/null
source "$PLATFORM/scripts/gate-lib.sh"
INTERNAL=""
for _ in $(seq 1 30); do
  INTERNAL=$(internal_status "$APP_ID")
  case "$INTERNAL" in COMPLETED|REJECTED|PENDING_REVIEW|KYC_FAILED|BUREAU_CHECK_FAILED|CORE_BANKING_FAILED|WAITING_DEPENDENCY) break ;; esac
  sleep 2
done
check "internal status from the ops API" "$(expected approve status)" "$INTERNAL"
check "the audit trail records the acceptance" yes "$(timeline_has "$APP_ID" OFFER_ACCEPTED)"
check "billable bureau enquiries" "$(expected approve enquiries)" "$(bureau_calls "$APP_ID")"
check "accounts opened by core banking" "$(expected approve accounts)" "$(account_count "$APP_ID")"
check "card-operations hand-off recorded" "$(expected approve handoff)" "$(handoff_of "$APP_ID")"
R=$(req GET /bff/applications); check "the application is listed for its owner" 1 "$(field "$R" "['applications'].__len__()")"

# Another customer cannot see it.
rm -f "$JAR"; JAR2=$(mktemp); JAR=$JAR2
MOBILE="8$(printf '%09d' $((RANDOM * 30000 + RANDOM)))"
req GET /bff/session >/dev/null; req POST /bff/auth/otp/send "{\"mobile\":\"$MOBILE\"}" >/dev/null
OTP=$(curl -s "http://127.0.0.1:18092/sim-admin/v1/test/last-code?msisdn=%2B91$MOBILE" | python3 -c 'import sys,json; print(json.load(sys.stdin)["code"])')
req POST /bff/auth/otp/verify "{\"code\":\"$OTP\"}" >/dev/null
R=$(req GET "/bff/applications/$APP_ID/status"); check "another customer gets not-found" 404 "$(code "$R")"
R=$(req POST /bff/logout); check "sign out" 200 "$(code "$R")"
R=$(req GET /bff/applications); check "after sign-out the API needs a session" 401 "$(code "$R")"

[ $FAILED = 0 ] && echo "Journey passed" || echo "Journey FAILED"
exit $FAILED
