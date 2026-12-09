#!/usr/bin/env bash
set -euo pipefail

state=''
run=''
output=''
name=''
work=''
stub_pid=''
cleanup_resources=false

copy_e2e_artifacts() {
  local source='nextjs-dynamic-api-manager/test-results'
  local destination="${AI_TEAM_E2E_ARTIFACTS:-}"
  local file relative dir
  local -a files=()
  [[ -n "$destination" && -d "$source" ]] || return 0
  mkdir -p -- "$destination" || { echo 'E2E_ARTIFACT_COPY_WARNING create destination failed' >&2; return 0; }
  mapfile -d '' -t files < <(find "$source" -type f \( -name '*.png' -o -name '*.webm' \) -print0)
  for file in "${files[@]}"; do
    relative=${file#"$source"/}
    if [[ $relative == */* ]]; then
      dir=${relative%/*}
    else
      dir=.
    fi
    mkdir -p -- "$destination/$dir" || { echo 'E2E_ARTIFACT_COPY_WARNING create subdirectory failed' >&2; continue; }
    cp -- "$file" "$destination/$relative" || echo 'E2E_ARTIFACT_COPY_WARNING copy failed' >&2
  done
}

cleanup() {
  local status=$?
  trap - EXIT TERM INT
  set +e
  copy_e2e_artifacts
  if [[ -n "$stub_pid" ]]; then kill "$stub_pid" 2>/dev/null || true; fi
  if [[ $cleanup_resources == true ]]; then
    if (( status != 0 )) && [[ -n "$output" ]]; then docker logs "$name-app" > "$output/fixture-app.log" 2>&1 || true; fi
    docker rm -fv "$name-app" "$name-pg" >/dev/null 2>&1 || true
    docker network rm "$name" >/dev/null 2>&1 || true
    rm -rf -- "$work"
  fi
  exit "$status"
}

trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

# This administrator-pinned runner never intercepts an API used by the browser checks or starts a
# Next.js preview server.  The only proxy is the fault-injecting one in front of the disposable
# fixture, used solely for the health.sh counterexamples below.
[[ ${AI_TEAM_E2E_EXPECTED_HEAD:-} =~ ^[0-9a-f]{40,64}$ ]] || { echo 'E2E_EXPECTED_HEAD_INVALID'; exit 10; }
echo '69dc07b084baebbffeb55f07ed74c4c874a3ee911cfd3c1a8f1e11b36cbb5a18  qa/source-fingerprint.py' | sha256sum -c - >/dev/null
echo '6f1ad816ac1675301877a10c8d1a08d1bacd6d8689f0aca5dc9aa150f8b8b7d2  qa/sandbox-check.cjs' | sha256sum -c - >/dev/null
state="${AI_TEAM_SANDBOX_HOME:?}/dynamic-api"
run="${AI_TEAM_OPERATION_ID:?}"
[[ $run =~ ^[0-9a-f]{32}$ ]] || exit 11
output="$state/e2e-runs/$run"
mkdir -p "$output"
expected=$(python3 qa/source-fingerprint.py)
port=$(tr -cd '0-9' < "$state/http-port")
base="http://127.0.0.1:$port/dynamic-api"
curl --fail --silent --show-error "$base/_ai-team/source.json" -o "$output/deployed-source.json"
python3 - "$output/deployed-source.json" "$expected" <<'PY'
import json,sys
actual=json.load(open(sys.argv[1]));expected=json.loads(sys.argv[2])
if actual != expected: raise SystemExit('E2E_DEPLOYED_SOURCE_MISMATCH')
print('E2E_DEPLOYED_SOURCE_MATCH '+expected['buildHash'])
PY
mapfile -t apps < <(docker ps --filter label=com.docker.compose.project=dynamic-api-sandbox --filter label=com.docker.compose.service=dynamic-api-app --format '{{.ID}}')
(( ${#apps[@]} == 1 )) || { echo 'E2E_DEPLOYMENT_NOT_UNIQUE'; exit 12; }
image=$(docker inspect --format '{{.Image}}' "${apps[0]}")
# Keep the browser toolchain project-local; do not replace the system Node.
node_home="$state/e2e-tools/node-v22.20.0-linux-x64"
if [[ ! -x "$node_home/bin/node" ]]; then
  mkdir -p "$state/e2e-tools"
  download=$(mktemp -d)
  curl --fail --silent --show-error --location https://nodejs.org/dist/v22.20.0/SHASUMS256.txt -o "$download/SHASUMS256.txt"
  curl --fail --silent --show-error --location https://nodejs.org/dist/v22.20.0/node-v22.20.0-linux-x64.tar.xz -o "$download/node-v22.20.0-linux-x64.tar.xz"
  (cd "$download" && grep ' node-v22.20.0-linux-x64.tar.xz$' SHASUMS256.txt | sha256sum -c -)
  tar -xJf "$download/node-v22.20.0-linux-x64.tar.xz" -C "$state/e2e-tools"
  rm -rf -- "$download"
fi
export PATH="$node_home/bin:$PATH"
version=$(python3 -c 'import json;d=json.load(open("nextjs-dynamic-api-manager/package-lock.json"));print(d["packages"]["node_modules/@playwright/test"]["version"])')
tools="$state/e2e-tools/$version"
if [[ ! -f "$tools/node_modules/@playwright/test/package.json" ]]; then
  mkdir -p "$tools"
  npm install --prefix "$tools" --no-audit --no-fund --save-exact "@playwright/test@$version"
fi
export PLAYWRIGHT_BROWSERS_PATH="$state/e2e-tools/browsers"
node "$tools/node_modules/playwright/cli.js" install --with-deps --only-shell chromium > "$output/browser-install.log" 2>&1
export AI_TEAM_E2E_PLAYWRIGHT="$tools/node_modules/@playwright/test"
export AI_TEAM_E2E_OUTPUT="$output"
export AI_TEAM_E2E_BASE="$base" AI_TEAM_E2E_MODE=main
node qa/sandbox-check.cjs

# Exact 3/4/0 datasets use the deployed immutable image with a disposable PostgreSQL instance.
# The original application's database, networks, volumes and service registrations are never changed.
name="dynamic-api-e2e-${run:0:12}"
work="/home/aiteam-docker/.cache/$name"
install -d -m 755 -o aiteam-docker -g aiteam-docker "$work"
cleanup_resources=true

# Offline order plain JAR from this commit's source (already proved equal to the deployed
# build fingerprint above), built in an isolated copy and checked entry by entry on the
# very same artifact.  No network: Gradle runs with --offline against the cache that
# ai-team-sandbox/start.sh filled with the same Gradle distribution.
order_gradle="$state/tools/gradle-8.7/bin/gradle"
[[ -x "$order_gradle" ]] || { echo "E2E_ORDER_JAR_GRADLE_MISSING $order_gradle"; exit 17; }
order_src="$work/order-jar-build"
mkdir -p "$order_src"
tar -C endpoints/order-endpoint --exclude=./build --exclude=./.gradle -cf - . | tar -C "$order_src" -xf -
set +e
"$order_gradle" --offline --no-daemon -p "$order_src" clean jar > "$output/order-jar-build.log" 2>&1
order_build_exit=$?
set -e
echo "$order_build_exit" > "$output/order-jar-build.rc"
echo "E2E_ORDER_JAR_BUILD mode=offline exit=$order_build_exit log=$output/order-jar-build.log"
(( order_build_exit == 0 )) || { tail -n 60 "$output/order-jar-build.log"; echo 'E2E_ORDER_JAR_OFFLINE_BUILD_FAILED'; exit 17; }
order_artifact="$output/order-endpoint-1.0-plain.jar"
cp -- "$order_src/build/libs/order-endpoint-1.0-plain.jar" "$order_artifact"
python3 - "$order_artifact" "$output/order-jar-entries.txt" <<'PY' || { echo 'E2E_ORDER_JAR_ENTRY_ASSERT_FAILED'; exit 17; }
import hashlib,sys,zipfile
path,listing=sys.argv[1],sys.argv[2]
with zipfile.ZipFile(path) as archive:
    if archive.testzip() is not None: raise SystemExit("E2E_ORDER_JAR_CORRUPT")
    names=[info.filename for info in archive.infolist()]
open(listing,"w",encoding="utf-8").write("".join(n+"\n" for n in names))
print(f"E2E_ORDER_JAR_ARTIFACT path={path} sha256={hashlib.sha256(open(path,'rb').read()).hexdigest()} entries={len(names)}")
print("E2E_ORDER_JAR_ENTRIES_BEGIN"); print("".join(n+"\n" for n in names),end=""); print("E2E_ORDER_JAR_ENTRIES_END")
required="com/sample/order/webservice/impl/OrderWebServiceImpl.class"
checks=[("required",required,sum(n==required for n in names),1),
        ("forbidden","BOOT-INF/",sum(n.startswith("BOOT-INF/") for n in names),0),
        ("forbidden","com/dynamicapi/",sum(n.startswith("com/dynamicapi/") for n in names),0)]
failed=False
for kind,entry,count,want in checks:
    ok=count==want; failed|=not ok
    print(f"E2E_ORDER_JAR_ASSERT {kind}={entry} count={count} expected={want} {'PASS' if ok else 'FAIL'}")
if failed: raise SystemExit(1)
PY
echo 'E2E_ORDER_JAR_PASS order-endpoint-1.0-plain.jar'
rm -rf -- "$order_src"
python3 - "$work" "$name-pg" <<'PY'
from pathlib import Path
import os,secrets,sys
p=Path(sys.argv[1]);password=secrets.token_hex(24)
(p/'postgres.env').write_text('POSTGRES_USER=aiteam_e2e\nPOSTGRES_DB=aiteam_e2e\nPOSTGRES_PASSWORD='+password+'\n')
(p/'data-source.properties').write_text('\n'.join(['dynamic.primary=webservice','dynamic.entity-scan=com.dynamicapi','dynamic.is-encrypt=false',
'dynamic.data-source-map[webservice].name=webservice','dynamic.data-source-map[webservice].url=jdbc:postgresql://'+sys.argv[2]+':5432/aiteam_e2e',
'dynamic.data-source-map[webservice].username=aiteam_e2e','dynamic.data-source-map[webservice].pa55word='+password,
'dynamic.data-source-map[webservice].driverClassName=org.postgresql.Driver','app.database.dialect=org.hibernate.dialect.PostgreSQLDialect',
'app.database.flyway-locations=classpath:db.postgresql'])+'\n')
PY
chown aiteam-docker:aiteam-docker "$work/"*
chmod 600 "$work/"*
pg=$(docker ps --filter label=com.docker.compose.service=postgres --format '{{.ID}}' | head -1)
test -n "$pg"
pg_image=$(docker inspect --format '{{.Image}}' "$pg")
docker network create "$name" >/dev/null
docker run -d --name "$name-pg" --network "$name" --memory 256m --env-file "$work/postgres.env" "$pg_image" >/dev/null
ready=false
for _ in $(seq 1 60); do if docker exec "$name-pg" pg_isready -U aiteam_e2e -d aiteam_e2e >/dev/null 2>&1; then ready=true; break; fi; sleep 1; done
[[ $ready == true ]] || { echo 'E2E_FIXTURE_POSTGRES_NOT_READY'; exit 13; }
mapfile -t app_command < <(docker inspect --format '{{json .Config.Cmd}}' "${apps[0]}" | python3 -c 'import json,sys;print("\n".join(x for x in json.load(sys.stdin) or [] if not x.startswith(("--dynamic.data-source-map","--dynamic.primary","--app.database.","--spring.datasource","--spring.flyway"))))')
docker run -d --name "$name-app" --network "$name" --memory 768m -e JAVA_TOOL_OPTIONS=-Xmx512m \
  -p 127.0.0.1::8080 --tmpfs /data:rw,mode=1777 \
  -v "$work/data-source.properties:/app/exploded/BOOT-INF/classes/data-source.properties:ro" "$image" "${app_command[@]}" > /dev/null
fixture_port=$(docker inspect --format '{{(index (index .NetworkSettings.Ports "8080/tcp") 0).HostPort}}' "$name-app")
fixture="http://127.0.0.1:$fixture_port/dynamic-api"
ready=false
for _ in $(seq 1 120); do if curl --fail --silent "$fixture/api/getControllers" > "$output/fixture-ready.json"; then ready=true; break; fi; sleep 1; done
[[ $ready == true ]] || { echo 'E2E_FIXTURE_APP_NOT_READY'; exit 14; }
curl --fail --silent "$fixture/_ai-team/source.json" -o "$output/fixture-source.json"
cmp "$output/deployed-source.json" "$output/fixture-source.json"
docker exec -i "$name-pg" psql -U aiteam_e2e -d aiteam_e2e -v ON_ERROR_STOP=1 > "$output/fixture-seed.log" <<'SQL'
INSERT INTO jar_file(id,name,status) VALUES ('qa-jar','qa-fixture.jar','A');
INSERT INTO endpoint(id,publish_uri,bean_name,jar_file_id,class_path,is_active,ignore_cdata)
SELECT 'qa-ep-id-'||n,'qa-ep-'||n,'qaBean'||n,'qa-jar','qa.fixture.Endpoint'||n,false,false FROM generate_series(1,3) n;
INSERT INTO controller(id,publish_uri,jar_file_id,class_path,is_active)
SELECT 'qa-rf-id-'||n,'qa-rf-'||n,'qa-jar','qa.fixture.Controller'||n,false FROM generate_series(1,4) n;
SQL
export AI_TEAM_E2E_BASE="$fixture" AI_TEAM_E2E_MODE=fixtures
node qa/sandbox-check.cjs
docker exec "$name-pg" psql -U aiteam_e2e -d aiteam_e2e -v ON_ERROR_STOP=1 -c 'DELETE FROM controller' > "$output/fixture-zero.log"
export AI_TEAM_E2E_MODE=zero
node qa/sandbox-check.cjs

# order counterexamples run ai-team-sandbox/prepare-order.sh (the same file start.sh runs) against
# the disposable fixture only.  The main deployment is read, never written: its stored order JAR is
# streamed out of the container to reproduce "JAR uploaded, Endpoint not created yet".
curl --fail --silent --show-error "$base/ws/getEndpoints" -o "$output/main-endpoints.json"
main_order_jar=$(python3 - "$output/main-endpoints.json" <<'PY'
import json,re,sys
rows=[r for r in json.load(open(sys.argv[1],encoding="utf-8")).get("data") or [] if r.get("publishUri")=="order"]
if len(rows)!=1 or not re.fullmatch(r"[0-9A-Za-z._-]+\.jar",rows[0].get("jarFileName") or ""): raise SystemExit("E2E_ORDER_MAIN_JAR_UNKNOWN")
print(rows[0]["jarFileName"])
PY
)
docker exec "${apps[0]}" cat -- "/data/jars/$main_order_jar" > "$work/order.jar"
pg_password=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$work/postgres.env")
order_env=(ORDER_JAR="$work/order.jar" ORDER_APP_CONTAINER="$name-app" ORDER_PG_CONTAINER="$name-pg"
  ORDER_PG_USER=aiteam_e2e ORDER_PG_DB=aiteam_e2e ORDER_PG_PASSWORD="$pg_password")
fixture_counts() {
  local files rows
  files=$(docker exec "$name-app" sh -c 'ls -1 /data/jars 2>/dev/null | grep -c "[.]jar$" || true')
  rows=$(docker exec "$name-pg" psql -U aiteam_e2e -d aiteam_e2e -v ON_ERROR_STOP=1 -Atqc 'SELECT count(*) FROM jar_file')
  [[ $files =~ ^[0-9]+$ && $rows =~ ^[0-9]+$ ]] || { echo "E2E_ORDER_COUNT_FAILED files=$files rows=$rows" >&2; return 1; }
  echo "$files $rows"
}
# (1) resume: upload once without creating the Endpoint, then prepare must reuse that JAR.
curl --fail --silent --show-error --form "file=@$work/order.jar" "$fixture/common/uploadJarFile" -o "$output/order-resume-upload.json"
python3 - "$output/order-resume-upload.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
if d.get("code")!=200 or not (d.get("data") or {}).get("jarFileId"): raise SystemExit("E2E_ORDER_RESUME_SETUP_FAILED")
PY
counts=$(fixture_counts)
read -r jars_before rows_before <<< "$counts"
set +e
env "${order_env[@]}" ORDER_BASE_URL="$fixture" bash ai-team-sandbox/prepare-order.sh > "$output/order-resume.log" 2>&1
resume_exit=$?
set -e
counts=$(fixture_counts)
read -r jars_after rows_after <<< "$counts"
echo "ORDER_COUNTEREXAMPLE_LOG_BEGIN resume"; cat "$output/order-resume.log"; echo "ORDER_COUNTEREXAMPLE_LOG_END resume"
echo "ORDER_RESUME_RESULT exit=$resume_exit jar_files=$jars_before->$jars_after jar_rows=$rows_before->$rows_after"
(( resume_exit == 0 )) && [[ $jars_before == "$jars_after" && $rows_before == "$rows_after" ]] \
  && grep -q '^ORDER_JAR_REUSED: ' "$output/order-resume.log" && ! grep -q 'ORDER_JAR_UPLOADED' "$output/order-resume.log" \
  && grep -q '^ORDER_MOCKS_READY: ' "$output/order-resume.log" \
  || { echo 'E2E_ORDER_RESUME_FAILED'; exit 15; }
echo 'ORDER_COUNTEREXAMPLE_PASS resume'
# (2) transport failure: nothing listens on 127.0.0.1:9 (discard port).
set +e
env "${order_env[@]}" ORDER_BASE_URL='http://127.0.0.1:9/dynamic-api' bash ai-team-sandbox/prepare-order.sh > "$output/order-transport.log" 2>&1
transport_exit=$?
set -e
echo "ORDER_COUNTEREXAMPLE_LOG_BEGIN transport"; cat "$output/order-transport.log"; echo "ORDER_COUNTEREXAMPLE_LOG_END transport"
echo "ORDER_TRANSPORT_RESULT exit=$transport_exit"
(( transport_exit == 22 )) && grep -Eq '^ORDER_API_TRANSPORT_ERROR op=ORDER_[A-Z_]+ ' "$output/order-transport.log" \
  || { echo 'E2E_ORDER_TRANSPORT_FAILED'; exit 15; }
echo 'ORDER_COUNTEREXAMPLE_PASS transport'
# (3) parse failure: a local stub answers every request with HTTP 200 and a non-JSON body.
cat > "$work/stub.py" <<'PY'
import http.server,sys
class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self):
        body=b"<html>not json</html>"
        self.send_response(200);self.send_header("Content-Type","text/html");self.send_header("Content-Length",str(len(body)));self.end_headers();self.wfile.write(body)
    do_GET=do_POST=reply
    def log_message(self,*args): pass
server=http.server.HTTPServer(("127.0.0.1",0),Handler)
open(sys.argv[1],"w").write(str(server.server_address[1]))
server.serve_forever()
PY
python3 "$work/stub.py" "$work/stub-port" &
stub_pid=$!
for _ in $(seq 1 20); do [[ -s "$work/stub-port" ]] && break; sleep 0.5; done
[[ -s "$work/stub-port" ]] || { echo 'E2E_ORDER_STUB_NOT_READY'; exit 15; }
set +e
env "${order_env[@]}" ORDER_BASE_URL="http://127.0.0.1:$(cat "$work/stub-port")/dynamic-api" bash ai-team-sandbox/prepare-order.sh > "$output/order-parse.log" 2>&1
parse_exit=$?
set -e
kill "$stub_pid" 2>/dev/null || true
stub_pid=''
echo "ORDER_COUNTEREXAMPLE_LOG_BEGIN parse"; cat "$output/order-parse.log"; echo "ORDER_COUNTEREXAMPLE_LOG_END parse"
echo "ORDER_PARSE_RESULT exit=$parse_exit"
(( parse_exit == 23 )) && grep -Eq '^ORDER_API_PARSE_ERROR op=ORDER_[A-Z_]+ ' "$output/order-parse.log" \
  || { echo 'E2E_ORDER_PARSE_FAILED'; exit 15; }
echo 'ORDER_COUNTEREXAMPLE_PASS parse'

# health.sh SOAP checks, run in order-only mode (HEALTH_ORDER_BASE_URL) against the
# disposable fixture that the resume case left fully prepared.  First the fixture itself
# and an unmodified pass-through proxy must be HEALTHY; then every failure case starts a
# fresh proxy that injects exactly one fault, and must exit non-zero, name the failed
# check, and never print HEALTHY.  The main deployment is never touched here.
cat > "$work/health-proxy.py" <<'PY'
import http.server,json,re,sys,urllib.error,urllib.request
upstream,mode,port_file,applied_file=sys.argv[1:5]
def applied():
    open(applied_file,"a").write(mode+"\n")
def drop_rows(data,predicate):
    d=json.loads(data);rows=d.get("data") or [];kept=[r for r in rows if not predicate(r)]
    if len(kept)==len(rows): return data
    d["data"]=kept;applied();return json.dumps(d,ensure_ascii=False).encode("utf-8")
def sub(pattern,replacement,data):
    out,n=re.subn(pattern,replacement,data,count=1)
    if n: applied()
    return out
def mutate(path,body,status,data):
    soap=path=="/dynamic-api/webservice/order"
    if mode=="endpoint_missing" and path.startswith("/dynamic-api/ws/getEndpoints"):
        return status,drop_rows(data,lambda r:r.get("publishUri")=="order")
    if mode in ("getorder_mock_missing","getorderstatus_mock_missing") and path.startswith("/dynamic-api/common/getResponseList"):
        method="getOrder" if mode=="getorder_mock_missing" else "getOrderStatus"
        return status,drop_rows(data,lambda r:r.get("method")==method)
    if mode=="wsdl_operation_missing" and path.startswith("/dynamic-api/webservice/order?") and "wsdl" in path.lower():
        out=data.replace(b'name="getOrderStatus"',b'name="removedOperation"')
        if out!=data: applied()
        return status,out
    status_element=rb'(<(?:[\w.-]+:)?status\b[^>]*>)\s*SHIPPED\s*(</)'
    if mode=="getorder_a001_wrong" and soap and b"GetOrderRequest" in body and b"A001" in body:
        return status,sub(status_element,rb"\1CANCELLED\2",data)
    if mode=="getorderstatus_a001_wrong" and soap and b"GetOrderStatusRequest" in body and b"A001" in body:
        return status,sub(status_element,rb"\1CANCELLED\2",data)
    if mode=="b999_http_200" and soap and b"B999" in body and status!=200:
        applied();return 200,data
    if mode=="b999_faultcode_notserver" and soap and b"B999" in body:
        return status,sub(rb'(<(?:[\w.-]+:)?faultcode\b[^>]*>\s*(?:[\w.-]+:)?)Server(\s*</)',rb"\1NotServer\2",data)
    return status,data
class Handler(http.server.BaseHTTPRequestHandler):
    def forward(self):
        length=int(self.headers.get("Content-Length") or 0)
        body=self.rfile.read(length) if length else b""
        headers={k:v for k,v in self.headers.items() if k.lower() in ("content-type","soapaction","accept")}
        request=urllib.request.Request(upstream+self.path,data=body if self.command=="POST" else None,headers=headers,method=self.command)
        try:
            with urllib.request.urlopen(request,timeout=60) as r: status,ctype,data=r.status,r.headers.get("Content-Type",""),r.read()
        except urllib.error.HTTPError as e: status,ctype,data=e.code,e.headers.get("Content-Type",""),e.read()
        status,data=mutate(self.path,body,status,data)
        self.send_response(status)
        if ctype: self.send_header("Content-Type",ctype)
        self.send_header("Content-Length",str(len(data)));self.end_headers();self.wfile.write(data)
    do_GET=do_POST=forward
    def log_message(self,*args): pass
server=http.server.ThreadingHTTPServer(("127.0.0.1",0),Handler)
open(port_file,"w").write(str(server.server_address[1]))
server.serve_forever()
PY
fixture_origin="http://127.0.0.1:$fixture_port"
start_health_proxy() {
  local mode="$1"
  rm -f -- "$work/health-proxy-port" "$work/health-proxy-$mode.applied"
  python3 "$work/health-proxy.py" "$fixture_origin" "$mode" "$work/health-proxy-port" "$work/health-proxy-$mode.applied" &
  stub_pid=$!
  for _ in $(seq 1 20); do [[ -s "$work/health-proxy-port" ]] && break; sleep 0.5; done
  [[ -s "$work/health-proxy-port" ]] || { echo "E2E_HEALTH_PROXY_NOT_READY $mode"; exit 16; }
  health_target="http://127.0.0.1:$(cat "$work/health-proxy-port")/dynamic-api"
}
stop_health_proxy() {
  kill "$stub_pid" 2>/dev/null || true
  wait "$stub_pid" 2>/dev/null || true
  stub_pid=''
}
# Every case is recorded (name|injected fault|expectation) so the end-of-run evidence summary
# can re-read each case's own log and exit code from disk.
health_manifest="$output/health-cases.txt"
rm -f -- "$health_manifest"
# run_health_case <case> <target> <expected HEALTH_FAILURES list or "healthy"> [marker]
run_health_case() {
  local case="$1" target="$2" expected="$3" marker="${4:-}" log="$output/health-$1.log" rc inject
  if [[ $expected == healthy ]]; then inject=none; else inject="$case"; fi
  printf '%s|%s|%s\n' "$case" "$inject" "$expected" >> "$health_manifest"
  set +e
  HEALTH_ORDER_BASE_URL="$target" bash ai-team-sandbox/health.sh > "$log" 2>&1
  rc=$?
  set -e
  echo "$rc" > "$output/health-$case.rc"
  echo "HEALTH_CASE_LOG_BEGIN $case"; cat "$log"; echo "HEALTH_CASE_LOG_END $case"
  echo "HEALTH_CASE_RESULT case=$case exit=$rc"
  if [[ $expected == healthy ]]; then
    (( rc == 0 )) && grep -q '^HEALTHY: scope=order ' "$log" && ! grep -q '^HEALTH_FAILURES:' "$log" \
      || { echo "E2E_HEALTH_CASE_FAILED $case"; exit 16; }
  else
    (( rc != 0 )) && ! grep -q 'HEALTHY' "$log" && grep -Fxq "HEALTH_FAILURES: $expected" "$log" \
      && { [[ -z $marker ]] || grep -Fq -- "$marker" "$log"; } \
      && grep -Fxq "${case}" "$work/health-proxy-$case.applied" 2>/dev/null \
      || { echo "E2E_HEALTH_CASE_FAILED $case"; exit 16; }
  fi
  echo "HEALTH_CASE_PASS $case"
}
run_health_case fixture "$fixture" healthy
start_health_proxy passthrough
run_health_case passthrough "$health_target" healthy
[[ ! -e "$work/health-proxy-passthrough.applied" ]] || { echo 'E2E_HEALTH_PROXY_ALTERED_PASSTHROUGH'; exit 16; }
stop_health_proxy
health_cases=(
  "endpoint_missing|order_endpoint=invalid|ORDER_ENDPOINT_STATE_MISMATCH"
  "getorder_mock_missing|order_mocks=invalid|ORDER_MOCK_STATE_MISMATCH: key=('getOrder', 'A001')"
  "getorderstatus_mock_missing|order_mocks=invalid|ORDER_MOCK_STATE_MISMATCH: key=('getOrderStatus', 'A001')"
  "wsdl_operation_missing|order_wsdl=invalid|ORDER_WSDL_OPERATIONS_MISSING: ['getOrderStatus']"
  "getorder_a001_wrong|order_get=invalid|ORDER_GET_RESPONSE_MISMATCH"
  "getorderstatus_a001_wrong|order_status=invalid|ORDER_STATUS_RESPONSE_MISMATCH"
  "b999_http_200|order_fault_status=200|order_fault=200"
  "b999_faultcode_notserver|order_fault=invalid|ORDER_FAULT_MISMATCH"
)
for entry in "${health_cases[@]}"; do
  IFS='|' read -r health_case health_expected health_marker <<< "$entry"
  start_health_proxy "$health_case"
  run_health_case "$health_case" "$health_target" "$health_expected" "$health_marker"
  stop_health_proxy
done
echo "HEALTH_COUNTEREXAMPLES_PASS healthy=2 failures=${#health_cases[@]}"
count=$(python3 - "$output" <<'PY'
import json,sys
from pathlib import Path
p=Path(sys.argv[1]);print(sum(json.load(open(p/(name+'.json')))['passed'] for name in ['main','fixtures','zero']))
PY
)
for mode in main fixtures zero; do
  result="$output/$mode.json"
  result_sha256="$(sha256sum "$result" | awk '{print $1}')"
  echo "E2E_RESULT_BEGIN mode=$mode head=$AI_TEAM_E2E_EXPECTED_HEAD build_hash=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1],encoding="utf-8"))["buildHash"])' "$output/deployed-source.json") sha256=$result_sha256"
  sed -E 's#(https?://)[^/@[:space:]]+:[^/@[:space:]]+@#\1[REDACTED]@#g' "$result"
  echo
  echo "E2E_RESULT_END mode=$mode sha256=$result_sha256"
done
# Compact evidence summary at the very end of the output (job records keep only the tail).
# Everything is re-read from the result files written above; a missing file or any mismatch
# with the assertions already made fails the run (17 = order JAR, 16 = health cases).
python3 - "$output" "$work" "${#health_cases[@]}" <<'PY'
import hashlib,sys,zipfile
from pathlib import Path
out,work,want_failures=Path(sys.argv[1]),Path(sys.argv[2]),int(sys.argv[3])
jar_bad=[];health_bad=[]
def text(path,bad):
    try: return path.read_text(encoding="utf-8")
    except OSError: bad.append(f"missing={path.name}"); return None
print("E2E_EVIDENCE_SUMMARY_BEGIN")
jar=out/"order-endpoint-1.0-plain.jar"
build_rc=(text(out/"order-jar-build.rc",jar_bad) or "").strip()
if build_rc!="0": jar_bad.append(f"build_exit={build_rc or 'missing'}")
listing=text(out/"order-jar-entries.txt",jar_bad)
try:
    digest=hashlib.sha256(jar.read_bytes()).hexdigest()
    with zipfile.ZipFile(jar) as archive: names=[i.filename for i in archive.infolist()]
except (OSError,zipfile.BadZipFile):
    jar_bad.append(f"unreadable={jar.name}"); digest="missing"; names=None
if listing is not None and names is not None and listing.splitlines()!=names: jar_bad.append("entries_listing_differs_from_jar")
entries=listing.splitlines() if listing is not None else []
print(f"E2E_ORDER_JAR path={jar} sha256={digest} build_exit={build_rc or 'missing'} entries={len(entries)}")
required="com/sample/order/webservice/impl/OrderWebServiceImpl.class"
for kind,entry,count,want in [("required",required,sum(n==required for n in entries),1),
        ("forbidden","BOOT-INF/",sum(n.startswith("BOOT-INF/") for n in entries),0),
        ("forbidden","com/dynamicapi/",sum(n.startswith("com/dynamicapi/") for n in entries),0)]:
    ok=count==want and listing is not None
    if not ok: jar_bad.append(f"{kind}={entry}")
    print(f"E2E_ORDER_JAR_ASSERT {kind}={entry} count={count} expected={want} {'PASS' if ok else 'FAIL'}")
manifest=text(out/"health-cases.txt",health_bad) or ""
cases=[line.split("|",2) for line in manifest.splitlines() if line]
healthy_n=sum(c[2]=="healthy" for c in cases if len(c)==3); failure_n=sum(c[2]!="healthy" for c in cases if len(c)==3)
for parts in cases:
    if len(parts)!=3: health_bad.append(f"manifest_line={'|'.join(parts)}"); continue
    case,inject,expected=parts
    log=text(out/f"health-{case}.log",health_bad); rc=(text(out/f"health-{case}.rc",health_bad) or "").strip()
    lines=(log or "").splitlines()
    failures=next((l[len("HEALTH_FAILURES:"):].strip() for l in lines if l.startswith("HEALTH_FAILURES:")),"-")
    healthy=any("HEALTHY" in l for l in lines)
    marks=work/f"health-proxy-{case}.applied"
    applied=marks.is_file()
    if expected=="healthy":
        ok=rc=="0" and any(l.startswith("HEALTHY: scope=order ") for l in lines) and failures=="-" and not applied
    else:
        ok=(rc.isdigit() and rc!="0" and not healthy and f"HEALTH_FAILURES: {expected}" in lines
            and applied and case in marks.read_text(encoding="utf-8").splitlines())
    if log is None or not ok: health_bad.append(case)
    last=lines[-1] if lines else "-"
    print(f"E2E_HEALTH_CASE case={case} inject={inject} exit={rc or 'missing'} HEALTH_FAILURES={failures} HEALTHY={'yes' if healthy else 'no'} applied={'yes' if applied else 'no'} {'PASS' if ok and log is not None else 'FAIL'} last_line={last[:160]}")
if healthy_n!=2 or failure_n!=want_failures: health_bad.append(f"case_count healthy={healthy_n} failures={failure_n}")
print(f"E2E_HEALTH_CASES healthy={healthy_n} failures={failure_n} expected_healthy=2 expected_failures={want_failures}")
print("E2E_EVIDENCE_SUMMARY_END")
if jar_bad: print("E2E_EVIDENCE_SUMMARY_INCONSISTENT order_jar "+" ".join(jar_bad)); raise SystemExit(17)
if health_bad: print("E2E_EVIDENCE_SUMMARY_INCONSISTENT health "+" ".join(health_bad)); raise SystemExit(16)
PY
echo "E2E_ARTIFACTS $output"
echo "AI_TEAM_SANDBOX_E2E_PASS $AI_TEAM_E2E_EXPECTED_HEAD $count"
