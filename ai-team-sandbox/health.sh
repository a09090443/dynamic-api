#!/usr/bin/env bash
set -euo pipefail

api() {
  local label="$1" out="$2" status
  shift 2
  status="$(curl --silent --show-error --output "${out}" --write-out '%{http_code}' "$@")"
  [[ "${status}" == 200 ]] || { echo "${label}_HTTP_ERROR: ${status} body=$(<"${out}")" >&2; exit 12; }
  python3 - "${out}" "${label}" <<'PY'
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
if d.get("code")!=200: raise SystemExit(f"{sys.argv[2]}_API_ERROR: code={d.get('code')} message={d.get('message')}")
PY
}

# Formal deployment check (default).  Defined first and called at the end of
# the file, after check_order is defined.
check_deployment() {
state_dir="${AI_TEAM_SANDBOX_HOME:?}/dynamic-api"
deployment_file="${state_dir}/restful-deployment.json"
credential_file="${state_dir}/postgres.env"
test -s "${deployment_file}"
test -s "${credential_file}"
set -a
# shellcheck disable=SC1090
source "${credential_file}"
set +a
port="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["port"])' "${deployment_file}")"

mapfile -t containers < <(docker ps --filter 'label=com.docker.compose.project=dynamic-api-sandbox' --filter 'label=com.docker.compose.service=dynamic-api-app' --format '{{.ID}}')
(( ${#containers[@]} == 1 )) || { echo "HEALTH_CONTAINER_NOT_UNIQUE: ${#containers[@]}" >&2; exit 10; }
container_id="${containers[0]}"
health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${container_id}")"
[[ "${health}" == healthy || "${health}" == none ]] || { echo "HEALTH_CONTAINER_UNHEALTHY: ${health}" >&2; exit 11; }

mapfile -t postgres_containers < <(docker ps --filter 'label=com.docker.compose.project=ai-team-bestpartner' --filter 'label=com.docker.compose.service=postgres' --format '{{.ID}}')
(( ${#postgres_containers[@]} == 1 )) || { echo "HEALTH_POSTGRES_CONTAINER_NOT_UNIQUE: ${#postgres_containers[@]}" >&2; exit 17; }
postgres_id="${postgres_containers[0]}"
postgres_health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${postgres_id}")"
[[ "${postgres_health}" == healthy ]] || { echo "HEALTH_POSTGRES_UNHEALTHY: ${postgres_health}" >&2; exit 18; }
postgres_image="$(docker inspect --format '{{.Config.Image}}' "${postgres_id}")"
postgres_version="$(printf '%s\n' "${POSTGRES_PASSWORD}" | docker exec -i "${postgres_id}" sh -c 'IFS= read -r PGPASSWORD; export PGPASSWORD; psql -h 127.0.0.1 -U dynamic_api -d dynamic_api -Atq -c "SHOW server_version_num"')"
(( postgres_version >= 140000 )) || { echo "HEALTH_POSTGRES_VERSION_TOO_OLD: ${postgres_version}" >&2; exit 19; }

database_state="$(printf '%s\n' "${POSTGRES_PASSWORD}" | docker exec -i "${postgres_id}" sh -c 'IFS= read -r PGPASSWORD; export PGPASSWORD; psql -h 127.0.0.1 -U dynamic_api -d dynamic_api -Atq -c "SELECT (SELECT count(*) FROM flyway_schema_history WHERE success), (SELECT count(*) FROM information_schema.tables WHERE table_schema='\''public'\'' AND table_name IN ('\''controller'\'','\''jar_file'\'','\''mock_response'\'','\''endpoint'\'')), (SELECT count(*) FROM controller WHERE publish_uri IN ('\''company'\'','\''example'\'','\''inventory'\'','\''b2c'\'') AND is_active), (SELECT count(*) FROM mock_response WHERE publish_uri='\''company'\'' AND method='\''getResponseData'\'' AND service_type='\''RESTFUL'\'' AND is_active)"')"
[[ "${database_state}" == "1|4|4|1" ]] || { echo "HEALTH_POSTGRES_DATA_MISMATCH: ${database_state}" >&2; exit 20; }
docker volume inspect dynamic-api-sandbox-postgres-data >/dev/null || { echo "HEALTH_ABANDONED_POSTGRES_VOLUME_MISSING" >&2; exit 23; }

mapfile -t expected_sqlite_volumes < <(python3 -c 'import json,sys; print("\n".join(json.load(open(sys.argv[1])).get("sqliteVolumes",[])))' "${deployment_file}")
(( ${#expected_sqlite_volumes[@]} >= 1 )) || { echo "HEALTH_SQLITE_VOLUME_RECORD_MISSING" >&2; exit 21; }
for volume in "${expected_sqlite_volumes[@]}"; do
  docker volume inspect "${volume}" >/dev/null || { echo "HEALTH_SQLITE_VOLUME_MISSING: ${volume}" >&2; exit 22; }
done

base="http://127.0.0.1:${port}/dynamic-api"
tmp="$(mktemp -d)"; trap 'rm -rf "${tmp}"' EXIT

homepage="$(curl --silent --show-error --output /dev/null --write-out '%{http_code}' "${base}/")"
[[ "${homepage}" =~ ^2[0-9][0-9]$ ]] || { echo "HOMEPAGE_HTTP_ERROR: ${homepage}" >&2; exit 13; }
api controllers "${tmp}/controllers.json" "${base}/api/getControllers"
python3 - "${tmp}/controllers.json" "${deployment_file}" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
saved=json.load(open(sys.argv[2],encoding="utf-8"))["controllers"]
for uri,state in saved.items():
 xs=[x for x in rows if x.get("publishUri")==uri]
 if len(xs)!=1 or xs[0].get("id")!=state["serviceId"] or xs[0].get("jarFileId")!=state["jarFileId"] or xs[0].get("classPath")!=state["classPath"] or xs[0].get("isActive") is not True:
  raise SystemExit(f"controller mismatch: {uri} {xs}")
PY
route() {
  local label="$1" expected="$2"; shift 2
  local out="${tmp}/${label}.out" status
  status="$(curl --silent --show-error --output "${out}" --write-out '%{http_code}' "$@")"
  if [[ ! "${status}" =~ ^2[0-9][0-9]$ ]] && ! grep -Fq 'MOCK_RESPONSE_NOT_FOUND' "${out}"; then
    failures+=("${label}_route_status=${status}")
  fi
  printf -v "${expected}" '%s' "${status}"
  printf '%s_body=%q\n' "${label}" "$(tr '\r\n' '  ' < "${out}" | head -c 300)"
}

failures=()
company_condition='{"name":"Acme","address":"Taipei","phone":"0200000000","email":"a@acme.test","website":"https://acme.test","description":"sandbox"}'
company_response='{"name":"Acme","address":"Taipei","phone":"0200000000","email":"a@acme.test","website":"https://acme.test","description":"sandbox"}'
api company_mocks "${tmp}/company-mocks.json" --request POST --header 'Content-Type: application/json' --data '{"publishUri":"company","serviceType":"RESTFUL"}' "${base}/common/getResponseList"
if ! python3 - "${tmp}/company-mocks.json" "${tmp}/company-condition.json" "${company_condition}" "${company_response}" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
xs=[x for x in rows if x.get("method")=="getResponseData"]
if len(xs)!=1 or xs[0].get("condition")!=sys.argv[3] or xs[0].get("responseContent")!=sys.argv[4] or xs[0].get("isActive") is not True:
    raise SystemExit(f"COMPANY_MOCK_STATE_MISMATCH: {xs}")
json.loads(sys.argv[3])
open(sys.argv[2],"w",encoding="utf-8").write(sys.argv[3])
PY
then
  failures+=("company_mock=invalid")
  printf '%s' "${company_condition}" > "${tmp}/company-condition.json"
fi
route company company_status --request POST --header 'Content-Type: application/json' --data-binary "@${tmp}/company-condition.json" "${base}/company/data"
route example example_status "${base}/example/response"
route inventory inventory_status "${base}/inventory/items/__service_check_missing__"
route b2c b2c_status --request POST "${base}/b2c/mtk/SmSend?username=service-check&password=service-check&dstaddr=0900000000"

openapi_status="$(curl --silent --show-error --output "${tmp}/openapi.json" --write-out '%{http_code}' "${base}/api/getOpenApi")"
if [[ "${openapi_status}" == 200 ]]; then
  if ! python3 - "${tmp}/openapi.json" <<'PY'
import json,sys
paths=(json.load(open(sys.argv[1],encoding="utf-8")).get("paths") or {}).keys()
missing=[prefix for prefix in ("/company","/example","/inventory","/b2c") if not any(path==prefix or path.startswith(prefix+"/") for path in paths)]
if missing: raise SystemExit(f"OPENAPI_PATHS_MISSING: {missing}; paths={sorted(paths)}")
PY
  then
    failures+=("openapi_paths=missing")
  fi
else
  failures+=("openapi_status=${openapi_status}")
fi

check_order

for suffix in /wsdl /wsdl/; do
  code="$(curl --silent --show-error --output /dev/null --write-out '%{http_code}' "${base}${suffix}")"
  if [[ "${code}" != 200 ]]; then
    failures+=("wsdl_route_${suffix}=${code}")
    printf 'WSDL_ROUTE_FAIL %s HTTP %s\n' "${suffix}" "${code}"
  else
    printf 'WSDL_ROUTE_PASS %s HTTP %s\n' "${suffix}" "${code}"
  fi
done

if (( ${#failures[@]} > 0 )); then
  echo "HEALTH_FAILURES: ${failures[*]} company_route=${company_status} example_route=${example_status} inventory_route=${inventory_status} b2c_route=${b2c_status} openapi=${openapi_status} order_wsdl=${order_wsdl_status} order_get=${order_get_status:-not-run} order_status=${order_status_status:-not-run} order_fault=${order_fault_status:-not-run}" >&2
  exit 16
fi

echo "HEALTHY: project=dynamic-api-sandbox port=${port} homepage=${homepage} container_health=${health} database=postgresql postgres_health=${postgres_health} postgres_image=${postgres_image} postgres_version_num=${postgres_version} flyway_migrations=1 schema_tables=4 controllers_in_postgres=4 company_mock_in_postgres=1 sqlite_volumes_preserved=${#expected_sqlite_volumes[@]} abandoned_postgres_volume_preserved=true controllers=company,example,inventory,b2c active=true unique=true openapi=${openapi_status} company_route=${company_status} example_route=${example_status} inventory_route=${inventory_status} b2c_route=${b2c_status} order_endpoint=active order_mocks=getOrder/A001,getOrderStatus/A001 order_wsdl=${order_wsdl_status} order_get=${order_get_status} order_status=${order_status_status} order_fault=${order_fault_status}"
exit 0
}

# Order SOAP checks.  Each check appends its own label to failures[]; the
# caller prints HEALTHY only after every check ran and failures[] is empty.
check_order() {
api order_endpoints "${tmp}/order-endpoints.json" "${base}/ws/getEndpoints"
if ! python3 - "${tmp}/order-endpoints.json" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
xs=[row for row in rows if row.get("publishUri")=="order"]
expected={"beanName":"orderWebServiceImpl","classPath":"com.sample.order.webservice.impl.OrderWebServiceImpl","ignoreCdata":False,"isActive":True}
if len(xs)!=1 or any(xs[0].get(key)!=value for key,value in expected.items()) or not xs[0].get("jarFileId"):
    raise SystemExit(f"ORDER_ENDPOINT_STATE_MISMATCH: {xs}")
PY
then
  failures+=("order_endpoint=invalid")
fi

order_get_response='<GetOrderResponse xmlns="http://order.sample.com/"><orderId>A001</orderId><customerName>王小明</customerName><status>SHIPPED</status><totalAmount>1280.00</totalAmount><orderDate>2026-11-01</orderDate></GetOrderResponse>'
order_status_response='<GetOrderStatusResponse xmlns="http://order.sample.com/"><orderId>A001</orderId><status>SHIPPED</status><updatedAt>2026-11-02T10:30:00</updatedAt></GetOrderStatusResponse>'
api order_mocks "${tmp}/order-mocks.json" --request POST --header 'Content-Type: application/json' \
  --data '{"publishUri":"order","serviceType":"ENDPOINT"}' "${base}/common/getResponseList"
if ! python3 - "${tmp}/order-mocks.json" "${order_get_response}" "${order_status_response}" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
expected={("getOrder","A001"):sys.argv[2],("getOrderStatus","A001"):sys.argv[3]}
for key,response in expected.items():
    xs=[row for row in rows if (row.get("method"),row.get("condition"))==key]
    if len(xs)!=1 or xs[0].get("responseContent")!=response or xs[0].get("isActive") is not True:
        raise SystemExit(f"ORDER_MOCK_STATE_MISMATCH: key={key} rows={xs}")
PY
then
  failures+=("order_mocks=invalid")
fi

order_wsdl_status="$(curl --silent --show-error --output "${tmp}/order.wsdl" --write-out '%{http_code}' "${base}/webservice/order?wsdl")"
if [[ "${order_wsdl_status}" == 200 ]]; then
  if ! python3 - "${tmp}/order.wsdl" <<'PY'
import sys,xml.etree.ElementTree as ET
root=ET.parse(sys.argv[1]).getroot()
if root.get("targetNamespace")!="http://order.sample.com/":
    raise SystemExit("ORDER_WSDL_NAMESPACE_MISMATCH")
operations={node.get("name") for node in root.iter() if node.tag.rsplit("}",1)[-1]=="operation"}
missing={"getOrder","getOrderStatus"}-operations
if missing: raise SystemExit(f"ORDER_WSDL_OPERATIONS_MISSING: {sorted(missing)}")
PY
  then
    failures+=("order_wsdl=invalid")
  fi
else
  failures+=("order_wsdl_status=${order_wsdl_status}")
fi

cat > "${tmp}/get-order-a001.xml" <<'XML'
<soapenv:Envelope xmlns:soapenv="http://schemas.xmlsoap.org/soap/envelope/" xmlns:ord="http://order.sample.com/"><soapenv:Header/><soapenv:Body><ord:GetOrderRequest><ord:orderId>A001</ord:orderId></ord:GetOrderRequest></soapenv:Body></soapenv:Envelope>
XML
cat > "${tmp}/get-order-status-a001.xml" <<'XML'
<soapenv:Envelope xmlns:soapenv="http://schemas.xmlsoap.org/soap/envelope/" xmlns:ord="http://order.sample.com/"><soapenv:Header/><soapenv:Body><ord:GetOrderStatusRequest><ord:orderId>A001</ord:orderId></ord:GetOrderStatusRequest></soapenv:Body></soapenv:Envelope>
XML
cat > "${tmp}/get-order-b999.xml" <<'XML'
<soapenv:Envelope xmlns:soapenv="http://schemas.xmlsoap.org/soap/envelope/" xmlns:ord="http://order.sample.com/"><soapenv:Header/><soapenv:Body><ord:GetOrderRequest><ord:orderId>B999</ord:orderId></ord:GetOrderRequest></soapenv:Body></soapenv:Envelope>
XML
soap_call() {
  local label="$1" request="$2" expected_status="$3" output="$4" status
  status="$(curl --silent --show-error --output "${output}" --write-out '%{http_code}' --request POST \
    --header 'Content-Type: text/xml; charset=utf-8' --data-binary "@${request}" "${base}/webservice/order")"
  printf -v "${label}" '%s' "${status}"
  [[ "${status}" == "${expected_status}" ]]
}
if ! soap_call order_get_status "${tmp}/get-order-a001.xml" 200 "${tmp}/get-order-a001.out"; then
  failures+=("order_get_status=${order_get_status}")
elif ! python3 - "${tmp}/get-order-a001.out" <<'PY'
import sys,xml.etree.ElementTree as ET
root=ET.parse(sys.argv[1]).getroot()
values={node.tag.rsplit("}",1)[-1]:node.text for node in root.iter()}
expected={"orderId":"A001","status":"SHIPPED","totalAmount":"1280.00"}
if any(values.get(k)!=v for k,v in expected.items()): raise SystemExit(f"ORDER_GET_RESPONSE_MISMATCH: {values}")
PY
then failures+=("order_get=invalid"); fi
if ! soap_call order_status_status "${tmp}/get-order-status-a001.xml" 200 "${tmp}/get-order-status-a001.out"; then
  failures+=("order_status_status=${order_status_status}")
elif ! python3 - "${tmp}/get-order-status-a001.out" <<'PY'
import sys,xml.etree.ElementTree as ET
root=ET.parse(sys.argv[1]).getroot()
values={node.tag.rsplit("}",1)[-1]:node.text for node in root.iter()}
expected={"status":"SHIPPED","updatedAt":"2026-11-02T10:30:00"}
if any(values.get(k)!=v for k,v in expected.items()): raise SystemExit(f"ORDER_STATUS_RESPONSE_MISMATCH: {values}")
PY
then failures+=("order_status=invalid"); fi
if ! soap_call order_fault_status "${tmp}/get-order-b999.xml" 500 "${tmp}/get-order-b999.out"; then
  failures+=("order_fault_status=${order_fault_status}")
elif ! python3 - "${tmp}/get-order-b999.out" <<'PY'
import sys,xml.etree.ElementTree as ET
root=ET.parse(sys.argv[1]).getroot()
values={node.tag.rsplit("}",1)[-1]:node.text for node in root.iter()}
faultcode=(values.get("faultcode") or "").strip()
# Compare the QName local part exactly, so "SOAP-ENV:Server" or "Server"
# pass while "NotServer" or "SOAP-ENV:NotServer" fail.
faultcode_local=faultcode.rsplit(":",1)[-1]
expected="No active mock response: publishUri=order, method=getOrder, condition=B999"
if faultcode_local!="Server" or expected not in values.get("faultstring",""):
    raise SystemExit(f"ORDER_FAULT_MISMATCH: {values}")
PY
then failures+=("order_fault=invalid"); fi
}

# Isolated order-only mode, used only by qa/sandbox-e2e.sh against a disposable
# fixture (or a fault-injecting proxy in front of it).  When
# HEALTH_ORDER_BASE_URL is unset the formal deployment check below runs exactly
# as before; when set it must be a loopback Dynamic API base URL, and only the
# order SOAP checks run (Endpoint, two Mocks, WSDL, two A001 calls, B999 Fault).
if [[ -n "${HEALTH_ORDER_BASE_URL:-}" ]]; then
  [[ "${HEALTH_ORDER_BASE_URL}" =~ ^http://127\.0\.0\.1:[0-9]+/dynamic-api$ ]] \
    || { echo "HEALTH_ORDER_BASE_URL_INVALID: ${HEALTH_ORDER_BASE_URL}" >&2; exit 24; }
  base="${HEALTH_ORDER_BASE_URL}"
  tmp="$(mktemp -d)"; trap 'rm -rf "${tmp}"' EXIT
  failures=()
  check_order
  if (( ${#failures[@]} > 0 )); then
    echo "HEALTH_FAILURES: ${failures[*]}" >&2
    echo "HEALTH_ORDER_STATUS: order_wsdl=${order_wsdl_status:-not-run} order_get=${order_get_status:-not-run} order_status=${order_status_status:-not-run} order_fault=${order_fault_status:-not-run}" >&2
    exit 16
  fi
  echo "HEALTHY: scope=order base=${base} order_endpoint=active order_mocks=getOrder/A001,getOrderStatus/A001 order_wsdl=${order_wsdl_status} order_get=${order_get_status} order_status=${order_status_status} order_fault=${order_fault_status}"
  exit 0
fi
check_deployment
