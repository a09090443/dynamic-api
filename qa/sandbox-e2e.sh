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

# This administrator-pinned runner never intercepts an API or starts a Next.js preview server.
[[ ${AI_TEAM_E2E_EXPECTED_HEAD:-} =~ ^[0-9a-f]{40,64}$ ]] || { echo 'E2E_EXPECTED_HEAD_INVALID'; exit 10; }
echo '69dc07b084baebbffeb55f07ed74c4c874a3ee911cfd3c1a8f1e11b36cbb5a18  qa/source-fingerprint.py' | sha256sum -c - >/dev/null
echo 'c57f4a810120db28e122dd67e0d153261d3d30c938b4d25167a6f6e29ff8add1  qa/sandbox-check.cjs' | sha256sum -c - >/dev/null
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
echo "E2E_ARTIFACTS $output"
echo "AI_TEAM_SANDBOX_E2E_PASS $AI_TEAM_E2E_EXPECTED_HEAD $count"
