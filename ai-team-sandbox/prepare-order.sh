#!/usr/bin/env bash
# Prepare the order SOAP example (JAR, Endpoint, two Mock responses) on one
# Dynamic API Manager instance.  start.sh runs it against the sandbox service;
# qa/sandbox-e2e.sh runs the same file against a disposable fixture instance to
# exercise the resume and failure paths.  Nothing is deleted, disabled or
# overwritten on any path: existing records are reused only when they match.
#
# Required environment:
#   ORDER_BASE_URL        e.g. http://127.0.0.1:18080/dynamic-api
#   ORDER_JAR             plain JAR built from endpoints/order-endpoint
#   ORDER_APP_CONTAINER   manager container whose jar.file.dir is /data/jars
#   ORDER_PG_CONTAINER, ORDER_PG_USER, ORDER_PG_DB, ORDER_PG_PASSWORD
#                         PostgreSQL used by that manager (read-only query)
#
# Exit codes / markers (stderr unless noted):
#   22 ORDER_API_TRANSPORT_ERROR op=<step>   curl failed, no HTTP reply
#   20 <step>_HTTP_ERROR                     HTTP status is not 200
#   23 ORDER_API_PARSE_ERROR op=<step>       body is not a JSON object
#   19 <step>_API_ERROR                      wrapper code is not 200
#   33/34 ORDER_ENDPOINT_CONFLICT, 35 ORDER_MOCK_CONFLICT, 36 ORDER_JAR_DIGEST_FAILED,
#   37 ORDER_JAR_STORE_UNREADABLE, 38 ORDER_JAR_LOOKUP_FAILED,
#   39 ORDER_JAR_AMBIGUOUS / ORDER_JAR_STATE_MISMATCH, 40 ORDER_PREPARE_INPUT_INVALID
#   stdout: ORDER_JAR_READY, ORDER_JAR_REUSED | ORDER_JAR_UPLOADED, ORDER_ENDPOINT_READY, ORDER_MOCKS_READY
set -euo pipefail

for variable in ORDER_BASE_URL ORDER_JAR ORDER_APP_CONTAINER ORDER_PG_CONTAINER ORDER_PG_USER ORDER_PG_DB ORDER_PG_PASSWORD; do
  [[ -n "${!variable:-}" ]] || { echo "ORDER_PREPARE_INPUT_INVALID: ${variable} is empty" >&2; exit 40; }
done
[[ -s "${ORDER_JAR}" ]] || { echo "ORDER_PREPARE_INPUT_INVALID: ORDER_JAR ${ORDER_JAR} is missing" >&2; exit 40; }
base_url="${ORDER_BASE_URL%/}"
order_jar="${ORDER_JAR}"
container_id="${ORDER_APP_CONTAINER}"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

# Management API helper.  Every failure exits non-zero with a marker naming the
# step.  The `|| curl_exit=$?` keeps `set -e` from ending the script inside the
# command substitution before the transport marker is printed.
api() {
  local label="$1" output="$2" status curl_exit=0 body="" parse_exit=0
  shift 2
  rm -f "${output}"
  status="$(curl --silent --show-error --max-time 60 --output "${output}" --write-out '%{http_code}' "$@")" || curl_exit=$?
  if (( curl_exit != 0 )); then
    echo "ORDER_API_TRANSPORT_ERROR op=${label} curl_exit=${curl_exit} status=${status:-none}" >&2
    exit 22
  fi
  if [[ "${status}" != 200 ]]; then
    [[ -f "${output}" ]] && body="$(head -c 2000 "${output}")"
    echo "${label}_HTTP_ERROR: status=${status} body=${body}" >&2
    exit 20
  fi
  python3 - "${output}" "${label}" <<'PY' || parse_exit=$?
import json,sys
path,label=sys.argv[1:3]
try:
    with open(path,encoding="utf-8") as stream:
        d=json.load(stream)
except (OSError,ValueError) as error:
    print(f"ORDER_API_PARSE_ERROR op={label} error={type(error).__name__}: {error}",file=sys.stderr)
    raise SystemExit(23)
if not isinstance(d,dict):
    print(f"ORDER_API_PARSE_ERROR op={label} error=body is not a JSON object",file=sys.stderr)
    raise SystemExit(23)
if d.get("code") != 200:
    print(f"{label}_API_ERROR: code={d.get('code')} message={d.get('message')}",file=sys.stderr)
    raise SystemExit(19)
PY
  if (( parse_exit != 0 )); then
    # A crash of the checker itself (any other code) is still reported per step.
    (( parse_exit == 19 || parse_exit == 23 )) || echo "ORDER_API_PARSE_ERROR op=${label} checker_exit=${parse_exit}" >&2
    exit "${parse_exit}"
  fi
}

# Gradle writes fresh ZIP entry timestamps on every `jar` run, so the SHA-256 of
# the whole archive differs between builds of identical source.  Compare a
# content digest instead: take every file entry (directory entries carry no
# content), sort by entry name, hash each entry's decompressed bytes, and hash
# the "name NUL entry-sha256 LF" lines into one SHA-256.  Duplicate entry names
# or an unreadable archive fail instead of producing a digest.
jar_content_digest() {
  python3 - "$1" <<'PY'
import hashlib,sys,zipfile
total=hashlib.sha256()
with zipfile.ZipFile(sys.argv[1]) as archive:
    names=[info.filename for info in archive.infolist() if not info.is_dir()]
    if not names or len(names)!=len(set(names)):
        raise SystemExit("JAR_CONTENT_DIGEST_INVALID: empty archive or duplicate entry names")
    for name in sorted(names):
        entry=hashlib.sha256()
        with archive.open(name) as stream:
            for chunk in iter(lambda: stream.read(1<<20), b""):
                entry.update(chunk)
        total.update(name.encode("utf-8")+b"\0"+entry.hexdigest().encode("ascii")+b"\n")
print(total.hexdigest())
PY
}

if ! order_jar_digest="$(jar_content_digest "${order_jar}")"; then
  echo "ORDER_JAR_DIGEST_FAILED: ${order_jar}" >&2
  exit 36
fi
echo "ORDER_JAR_READY: content_sha256=${order_jar_digest}"

api ORDER_ENDPOINTS "${tmp}/order-endpoints.json" "${base_url}/ws/getEndpoints"
order_endpoint_count="$(python3 - "${tmp}/order-endpoints.json" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
print(sum(row.get("publishUri")=="order" for row in rows))
PY
)"
if [[ "${order_endpoint_count}" == 0 ]]; then
  # Resume safely when an earlier run uploaded the JAR but stopped before the
  # Endpoint was created.  The management API cannot list uploaded JARs, so
  # stream jar.file.dir (/data/jars) out of the container with tar (works for
  # volumes and tmpfs alike), digest every stored JAR with the same content
  # algorithm, and look the matching file names up in JAR_FILE with a
  # read-only query.  A match is reusable only when its row is unused
  # (STATUS='I') and no Endpoint or controller references it.
  #   0 reusable -> upload once; 1 -> reuse it; more than 1 -> ORDER_JAR_AMBIGUOUS.
  mkdir -p "${tmp}/stored-jars"
  if ! docker exec "${container_id}" sh -c 'mkdir -p /data/jars && tar -C /data/jars -cf - .' | tar -xf - -C "${tmp}/stored-jars"; then
    echo "ORDER_JAR_STORE_UNREADABLE: cannot read /data/jars from ${container_id}" >&2
    exit 37
  fi
  stored_list="$(python3 - "${tmp}/stored-jars" "${order_jar_digest}" <<'PY'
import hashlib,os,re,sys,zipfile
directory,expected=sys.argv[1],sys.argv[2]
def digest(path):
    total=hashlib.sha256()
    with zipfile.ZipFile(path) as archive:
        names=[info.filename for info in archive.infolist() if not info.is_dir()]
        if not names or len(names)!=len(set(names)):
            return None
        for name in sorted(names):
            entry=hashlib.sha256()
            with archive.open(name) as stream:
                for chunk in iter(lambda: stream.read(1<<20), b""):
                    entry.update(chunk)
            total.update(name.encode("utf-8")+b"\0"+entry.hexdigest().encode("ascii")+b"\n")
    return total.hexdigest()
for name in sorted(os.listdir(directory)):
    if not re.fullmatch(r"[0-9A-Fa-f-]{36}\.jar",name):
        continue
    try:
        if digest(os.path.join(directory,name))==expected:
            print(name)
    except (OSError,zipfile.BadZipFile,ValueError):
        continue  # an unreadable foreign JAR cannot be the order JAR
PY
  )"
  stored_order_jars=()
  [[ -n "${stored_list}" ]] && mapfile -t stored_order_jars <<< "${stored_list}"
  order_jar_id=""
  order_jar_name=""
  if (( ${#stored_order_jars[@]} > 0 )); then
    name_list="$(printf "'%s'," "${stored_order_jars[@]}")"
    name_list="${name_list%,}"
    jar_lookup_sql="SELECT j.name, j.id, j.status, (SELECT count(*) FROM endpoint e WHERE e.jar_file_id=j.id)+(SELECT count(*) FROM controller c WHERE c.jar_file_id=j.id) FROM jar_file j WHERE j.name IN (${name_list}) ORDER BY j.name"
    if ! jar_rows="$(printf '%s\n' "${ORDER_PG_PASSWORD}" | docker exec -i "${ORDER_PG_CONTAINER}" sh -c 'IFS= read -r PGPASSWORD; export PGPASSWORD; psql -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$1" -d "$2" -Atq -c "$3"' sh "${ORDER_PG_USER}" "${ORDER_PG_DB}" "${jar_lookup_sql}")"; then
      echo "ORDER_JAR_LOOKUP_FAILED: read-only JAR_FILE query failed" >&2
      exit 38
    fi
    reusable_order_jars=()
    reusable_list="$(printf '%s\n' "${jar_rows}" | awk -F'|' 'NF==4 && $3=="I" && $4=="0" {print $2" "$1}')"
    [[ -n "${reusable_list}" ]] && mapfile -t reusable_order_jars <<< "${reusable_list}"
    echo "ORDER_JAR_STORED_CANDIDATES: content_match=${#stored_order_jars[@]} reusable=${#reusable_order_jars[@]}"
    if (( ${#reusable_order_jars[@]} > 1 )); then
      echo "ORDER_JAR_AMBIGUOUS: ${#reusable_order_jars[@]} unused stored JARs match content_sha256=${order_jar_digest}: ${reusable_order_jars[*]}" >&2
      exit 39
    fi
    if (( ${#reusable_order_jars[@]} == 1 )); then
      read -r order_jar_id order_jar_name <<< "${reusable_order_jars[0]}"
      [[ -n "${order_jar_id}" && "${order_jar_name}" =~ ^[0-9A-Fa-f-]{36}\.jar$ ]] \
        || { echo "ORDER_JAR_STATE_MISMATCH: unexpected JAR_FILE row ${reusable_order_jars[0]}" >&2; exit 39; }
      echo "ORDER_JAR_REUSED: jarFileId=${order_jar_id} jarFileName=${order_jar_name} content_sha256=${order_jar_digest}"
    fi
  fi
  if [[ -z "${order_jar_id}" ]]; then
    api ORDER_JAR_UPLOAD "${tmp}/order-upload.json" --request POST --form "file=@${order_jar}" "${base_url}/common/uploadJarFile"
    upload_row="$(python3 - "${tmp}/order-upload.json" <<'PY'
import json,sys
data=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or {}
jar_id,jar_name=data.get("jarFileId"),data.get("jarFileName")
if not jar_id or not jar_name:
    raise SystemExit("ORDER_JAR_UPLOAD_RESPONSE_INVALID")
print(jar_id,jar_name)
PY
    )"
    read -r order_jar_id order_jar_name <<< "${upload_row}"
    echo "ORDER_JAR_UPLOADED: jarFileId=${order_jar_id} jarFileName=${order_jar_name}"
  fi
  python3 - "${tmp}/order-endpoint-create.json" "${order_jar_id}" <<'PY'
import json,sys
json.dump({"publishUri":"order","beanName":"orderWebServiceImpl",
           "classPath":"com.sample.order.webservice.impl.OrderWebServiceImpl",
           "jarFileId":sys.argv[2],"ignoreCdata":False},open(sys.argv[1],"w",encoding="utf-8"),separators=(",",":"))
PY
  api ORDER_ENDPOINT_CREATE "${tmp}/order-endpoint-created.json" --request POST --header 'Content-Type: application/json' \
    --data-binary "@${tmp}/order-endpoint-create.json" "${base_url}/ws/saveWebService"
  echo "ORDER_ENDPOINT_CREATED"
elif [[ "${order_endpoint_count}" != 1 ]]; then
  echo "ORDER_ENDPOINT_CONFLICT: count=${order_endpoint_count}" >&2
  exit 33
fi

api ORDER_ENDPOINT_STATE "${tmp}/order-endpoint-state.json" "${base_url}/ws/getEndpoints"
endpoint_row="$(python3 - "${tmp}/order-endpoint-state.json" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
xs=[row for row in rows if row.get("publishUri")=="order"]
if len(xs)!=1:
    raise SystemExit(f"ORDER_ENDPOINT_CONFLICT: count={len(xs)}")
row=xs[0]
expected={"beanName":"orderWebServiceImpl","classPath":"com.sample.order.webservice.impl.OrderWebServiceImpl","ignoreCdata":False}
bad={key:(row.get(key),value) for key,value in expected.items() if row.get(key)!=value}
if bad or not row.get("jarFileId") or not row.get("jarFileName"):
    raise SystemExit(f"ORDER_ENDPOINT_CONFLICT: fields={bad} row={row}")
print("true" if row.get("isActive") is True else "false",row["jarFileId"],row["jarFileName"])
PY
)" || exit 33
read -r order_endpoint_active order_jar_id order_jar_name <<< "${endpoint_row}"
# Read the stored JAR out of the container and digest it with the same
# algorithm.  A missing file, unreadable archive or different content digest is
# a conflict; nothing is overwritten, deleted or disabled.
[[ "${order_jar_name}" =~ ^[0-9A-Za-z._-]+$ && "${order_jar_name}" != .* ]] \
  || { echo "ORDER_ENDPOINT_CONFLICT: invalid jarFileName=${order_jar_name}" >&2; exit 34; }
if ! docker exec "${container_id}" cat -- "/data/jars/${order_jar_name}" > "${tmp}/container-order.jar" \
  || ! container_order_digest="$(jar_content_digest "${tmp}/container-order.jar")"; then
  echo "ORDER_ENDPOINT_CONFLICT: /data/jars/${order_jar_name} is missing or unreadable" >&2
  exit 34
fi
[[ "${container_order_digest}" == "${order_jar_digest}" ]] \
  || { echo "ORDER_ENDPOINT_CONFLICT: jar content digest differs (expected=${order_jar_digest} actual=${container_order_digest})" >&2; exit 34; }
echo "ORDER_JAR_STORED_MATCH: content_sha256=${container_order_digest}"
if [[ "${order_endpoint_active}" != true ]]; then
  api ORDER_ENDPOINT_ENABLE "${tmp}/order-endpoint-enable.json" "${base_url}/ws/switchWebService?publishUri=order&isActive=true"
fi
api ORDER_ENDPOINT_ENABLED "${tmp}/order-endpoint-enabled.json" "${base_url}/ws/getEndpoints"
python3 - "${tmp}/order-endpoint-enabled.json" "${order_jar_id}" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
xs=[row for row in rows if row.get("publishUri")=="order"]
if len(xs)!=1 or xs[0].get("jarFileId")!=sys.argv[2] or xs[0].get("isActive") is not True:
    raise SystemExit(f"ORDER_ENDPOINT_ENABLE_FAILED: {xs}")
PY
echo "ORDER_ENDPOINT_READY: publishUri=order active=true"

order_get_response='<GetOrderResponse xmlns="http://order.sample.com/"><orderId>A001</orderId><customerName>王小明</customerName><status>SHIPPED</status><totalAmount>1280.00</totalAmount><orderDate>2026-11-01</orderDate></GetOrderResponse>'
order_status_response='<GetOrderStatusResponse xmlns="http://order.sample.com/"><orderId>A001</orderId><status>SHIPPED</status><updatedAt>2026-11-02T10:30:00</updatedAt></GetOrderStatusResponse>'
api ORDER_MOCKS "${tmp}/order-mocks.json" --request POST --header 'Content-Type: application/json' \
  --data '{"publishUri":"order","serviceType":"ENDPOINT"}' "${base_url}/common/getResponseList"
python3 - "${tmp}/order-mocks.json" "${tmp}/order-mock-actions.json" "${order_get_response}" "${order_status_response}" <<'PY' || exit 35
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
expected={
 ("getOrder","A001"):sys.argv[3],
 ("getOrderStatus","A001"):sys.argv[4],
}
actions=[]
for key,response in expected.items():
    xs=[row for row in rows if (row.get("method"),row.get("condition"))==key]
    if len(xs)>1 or (xs and xs[0].get("responseContent")!=response):
        raise SystemExit(f"ORDER_MOCK_CONFLICT: key={key} rows={xs}")
    if not xs:
        actions.append({"action":"create","method":key[0],"condition":key[1],"responseContent":response})
    elif xs[0].get("isActive") is not True:
        actions.append({"action":"enable","id":xs[0].get("id"),"method":key[0]})
json.dump(actions,open(sys.argv[2],"w",encoding="utf-8"),ensure_ascii=False,separators=(",",":"))
PY
action_lines="$(python3 - "${tmp}/order-mock-actions.json" <<'PY'
import json,sys
for item in json.load(open(sys.argv[1],encoding="utf-8")):
    if item["action"]=="create": print("create",item["method"],item["responseContent"],sep="\t")
    else: print("enable",item.get("id") or "",item["method"],sep="\t")
PY
)"
while IFS=$'\t' read -r action value response; do
  [[ -n "${action}" ]] || continue
  if [[ "${action}" == create ]]; then
    python3 - "${tmp}/order-mock-create.json" "${value}" "${response}" <<'PY'
import json,sys
json.dump({"publishUri":"order","method":sys.argv[2],"condition":"A001","responseContent":sys.argv[3],
           "serviceType":"ENDPOINT"},open(sys.argv[1],"w",encoding="utf-8"),ensure_ascii=False,separators=(",",":"))
PY
    api "ORDER_MOCK_${value}_CREATE" "${tmp}/order-mock-${value}-created.json" --request POST --header 'Content-Type: application/json' \
      --data-binary "@${tmp}/order-mock-create.json" "${base_url}/common/saveMockResponse"
  else
    [[ -n "${value}" && "${value}" != None ]] || { echo "ORDER_MOCK_CONFLICT: missing id" >&2; exit 35; }
    api ORDER_MOCK_ENABLE "${tmp}/order-mock-enable.json" "${base_url}/common/switchResponse?id=${value}&isActive=true"
  fi
done <<< "${action_lines}"

# Newly created responses are disabled by contract, so query again and enable
# them by the server-assigned IDs.  The final read is the source of truth.
api ORDER_MOCKS_AFTER_CREATE "${tmp}/order-mocks-after-create.json" --request POST --header 'Content-Type: application/json' \
  --data '{"publishUri":"order","serviceType":"ENDPOINT"}' "${base_url}/common/getResponseList"
mock_id_lines="$(python3 - "${tmp}/order-mocks-after-create.json" "${order_get_response}" "${order_status_response}" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
expected={("getOrder","A001"):sys.argv[2],("getOrderStatus","A001"):sys.argv[3]}
for key,response in expected.items():
    xs=[row for row in rows if (row.get("method"),row.get("condition"))==key]
    if len(xs)!=1 or xs[0].get("responseContent")!=response or not xs[0].get("id"):
        raise SystemExit(f"ORDER_MOCK_CONFLICT: key={key} rows={xs}")
    if xs[0].get("isActive") is not True: print(xs[0]["id"])
PY
)" || exit 35
while IFS= read -r mock_id; do
  [[ -n "${mock_id}" ]] || continue
  api ORDER_MOCK_ENABLE "${tmp}/order-mock-enable-${mock_id}.json" "${base_url}/common/switchResponse?id=${mock_id}&isActive=true"
done <<< "${mock_id_lines}"
api ORDER_MOCKS_READY "${tmp}/order-mocks-ready.json" --request POST --header 'Content-Type: application/json' \
  --data '{"publishUri":"order","serviceType":"ENDPOINT"}' "${base_url}/common/getResponseList"
python3 - "${tmp}/order-mocks-ready.json" "${order_get_response}" "${order_status_response}" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
expected={("getOrder","A001"):sys.argv[2],("getOrderStatus","A001"):sys.argv[3]}
for key,response in expected.items():
    xs=[row for row in rows if (row.get("method"),row.get("condition"))==key]
    if len(xs)!=1 or xs[0].get("responseContent")!=response or xs[0].get("isActive") is not True:
        raise SystemExit(f"ORDER_MOCK_ENABLE_FAILED: key={key} rows={xs}")
PY
echo "ORDER_MOCKS_READY: getOrder/A001=true getOrderStatus/A001=true"
