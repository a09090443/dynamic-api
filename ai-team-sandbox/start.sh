#!/usr/bin/env bash
set -euo pipefail

source_fingerprint="$(python3 qa/source-fingerprint.py)"
repo_name="dynamic-api"
project_name="dynamic-api-sandbox"
service_name="dynamic-api-app"
state_dir="${AI_TEAM_SANDBOX_HOME:?}/${repo_name}"
port_file="${state_dir}/http-port"
deployment_file="${state_dir}/restful-deployment.json"
credential_file="${state_dir}/postgres.env"
runtime_config_dir="/home/aiteam-docker/.config/${project_name}"
runtime_data_source="${runtime_config_dir}/data-source.properties"
postgres_provider_project="ai-team-bestpartner"
postgres_provider_service="postgres"
gradle_version="8.7"
gradle_home="${state_dir}/tools/gradle-${gradle_version}"
order_project="endpoints/order-endpoint"
order_jar="${order_project}/build/libs/order-endpoint-1.0-plain.jar"

mkdir -p "${state_dir}"
test -s "${credential_file}"
chmod 600 "${credential_file}"
set -a
# The credential file is generated and retained only on the sandbox target.
# shellcheck disable=SC1090
source "${credential_file}"
set +a
install -d -m 700 -o aiteam-docker -g aiteam-docker "${runtime_config_dir}"

test -s "${port_file}"
service_port="$(tr -cd '0-9' < "${port_file}")"
[[ "${service_port}" =~ ^[0-9]+$ ]] || { echo "INVALID_STATE: saved HTTP port is not numeric" >&2; exit 10; }

mapfile -t containers < <(docker ps -a --filter "label=com.docker.compose.project=${project_name}" --filter "label=com.docker.compose.service=${service_name}" --format '{{.ID}}')
(( ${#containers[@]} == 1 )) || { echo "MANAGER_CONTAINER_NOT_UNIQUE: found ${#containers[@]}" >&2; exit 11; }
container_id="${containers[0]}"
if ss -H -ltn "sport = :${service_port}" | grep -q .; then
  [[ "$(docker ps --filter "publish=${service_port}" --format '{{.ID}}' | head -n 1)" == "${container_id}" ]] || { echo "PORT_IN_USE: ${service_port}" >&2; exit 12; }
fi
mapfile -t volumes < <(docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Name}}{{end}}{{end}}' "${container_id}")
(( ${#volumes[@]} >= 1 )) || { echo "DATA_VOLUME_MISSING" >&2; exit 13; }
mapfile -t postgres_provider_containers < <(docker ps \
  --filter "label=com.docker.compose.project=${postgres_provider_project}" \
  --filter "label=com.docker.compose.service=${postgres_provider_service}" \
  --format '{{.ID}}')
(( ${#postgres_provider_containers[@]} == 1 )) || { echo "POSTGRES_PROVIDER_NOT_UNIQUE: found ${#postgres_provider_containers[@]}" >&2; exit 24; }
postgres_provider_id="${postgres_provider_containers[0]}"
postgres_provider_health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${postgres_provider_id}")"
[[ "${postgres_provider_health}" == healthy ]] || { echo "POSTGRES_PROVIDER_UNHEALTHY: ${postgres_provider_health}" >&2; exit 25; }
postgres_provider_name="$(docker inspect --format '{{.Name}}' "${postgres_provider_id}" | sed 's#^/##')"
mapfile -t postgres_provider_networks < <(docker inspect --format '{{range $name, $_ := .NetworkSettings.Networks}}{{println $name}}{{end}}' "${postgres_provider_id}")
(( ${#postgres_provider_networks[@]} >= 1 )) || { echo "POSTGRES_PROVIDER_NETWORK_MISSING" >&2; exit 26; }
postgres_provider_network="${postgres_provider_networks[0]}"
umask 077
printf '%s\n' \
  'dynamic.primary=webservice' \
  'dynamic.entity-scan=com.dynamicapi' \
  'dynamic.is-encrypt=false' \
  'dynamic.data-source-map[webservice].name=webservice' \
  "dynamic.data-source-map[webservice].url=jdbc:postgresql://${postgres_provider_name}:5432/${POSTGRES_DB}" \
  "dynamic.data-source-map[webservice].username=${POSTGRES_USER}" \
  "dynamic.data-source-map[webservice].pa55word=${POSTGRES_PASSWORD}" \
  'dynamic.data-source-map[webservice].driverClassName=org.postgresql.Driver' \
  'app.database.dialect=org.hibernate.dialect.PostgreSQLDialect' \
  'app.database.flyway-locations=classpath:db.postgresql' \
  > "${runtime_data_source}"
chown aiteam-docker:aiteam-docker "${runtime_data_source}"
chmod 600 "${runtime_data_source}"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
old_image_id="$(docker inspect --format '{{.Image}}' "${container_id}")"
image_ref="dynamic-api-sandbox:preview-${AI_TEAM_OPERATION_ID:?}"
rollback_ref="dynamic-api-sandbox:rollback-preview"
docker tag "${old_image_id}" "${rollback_ref}"
reuse_candidate=false
candidate_image_id=""

# A restored container can retain a Compose label that points into an expired
# delivery directory.  Persist an equivalent definition under this project's
# sandbox state, using the live container contract without printing its env.
docker inspect "${container_id}" > "${tmp}/container-inspect.json"
compose_workdir="${state_dir}"
rollback_compose_file="${tmp}/rollback-compose.json"
compose_file="${state_dir}/compose.json"
python3 - "${tmp}/container-inspect.json" "${rollback_compose_file}" "${compose_file}" "${service_name}" "${image_ref}" "${rollback_ref}" "${service_port}" "${postgres_provider_name}" "${postgres_provider_network}" "${runtime_data_source}" <<'PY'
import copy,json,os,sys,tempfile

source=json.load(open(sys.argv[1],encoding="utf-8"))[0]
rollback_path,compose_path=sys.argv[2],sys.argv[3]
service_name,image_ref,rollback_ref,port=sys.argv[4],sys.argv[5],sys.argv[6],sys.argv[7]
database,user,password=os.environ["POSTGRES_DB"],os.environ["POSTGRES_USER"],os.environ["POSTGRES_PASSWORD"]
postgres_host,postgres_network=sys.argv[8],sys.argv[9]
runtime_data_source=sys.argv[10]
config=source["Config"]
host=source["HostConfig"]
environment=[item for item in (config.get("Env") or []) if item.split("=",1)[0] != "SPRING_APPLICATION_JSON"]
original_command=config.get("Cmd") or []
spring_config={
    "dynamic":{
        "data-source-map":{
            "webservice":{
                "name":"webservice",
                "url":f"jdbc:postgresql://{postgres_host}:5432/{database}",
                "username":user,
                "pa55word":password,
                "driverClassName":"org.postgresql.Driver",
            },
        },
    },
    "app":{
        "database":{
            "dialect":"org.hibernate.dialect.PostgreSQLDialect",
            "flyway-locations":"classpath:db.postgresql",
        },
    },
}
service={
    "image": image_ref,
    "command": original_command,
    "environment": environment,
    "ports": [f"{port}:8080"],
    "volumes": [],
}
restart=(host.get("RestartPolicy") or {}).get("Name")
if restart and restart != "no":
    service["restart"]=restart
health=config.get("Healthcheck")
if health and health.get("Test"):
    converted={"test":health["Test"]}
    for docker_key,compose_key in (("Interval","interval"),("Timeout","timeout"),("StartPeriod","start_period")):
        value=health.get(docker_key)
        if value: converted[compose_key]=f"{value / 1_000_000_000:g}s"
    if health.get("Retries") is not None: converted["retries"]=health["Retries"]
    service["healthcheck"]=converted
volumes={}
rollback_mounts=[]
for index,mount in enumerate(source.get("Mounts") or []):
    mount_type=mount.get("Type")
    if mount_type not in ("volume","bind"):
        continue
    target=mount.get("Destination")
    if not target:
        raise SystemExit("ROLLBACK_DEFINITION_INCOMPLETE: mount target missing")
    if mount_type == "volume":
        actual_source=mount.get("Name") or mount.get("Source")
        if not actual_source:
            raise SystemExit("ROLLBACK_DEFINITION_INCOMPLETE: volume source missing")
        key=f"preserved_{index}"
        volumes[key]={"external":True,"name":actual_source}
        candidate_mount={"type":"volume","source":key,"target":target}
        service["volumes"].append(candidate_mount)
        rollback_mount={"type":"volume","source":key,"target":target}
    else:
        actual_source=mount.get("Source")
        if not actual_source:
            raise SystemExit("ROLLBACK_DEFINITION_INCOMPLETE: bind source missing")
        rollback_mount={"type":"bind","source":actual_source,"target":target}
    if not mount.get("RW",True):
        rollback_mount["read_only"]=True
    rollback_mounts.append(rollback_mount)
if not volumes:
    raise SystemExit("DATA_VOLUME_MISSING")
rollback_networks={}
rollback_service_networks=[]
for index,network_name in enumerate(sorted((source.get("NetworkSettings") or {}).get("Networks") or {})):
    key=f"preserved_network_{index}"
    rollback_networks[key]={"external":True,"name":network_name}
    rollback_service_networks.append(key)
if not rollback_networks:
    raise SystemExit("ROLLBACK_DEFINITION_INCOMPLETE: network missing")
rollback_service=copy.deepcopy(service)
rollback_service["image"]=rollback_ref
rollback_service["volumes"]=rollback_mounts
rollback_service["networks"]=rollback_service_networks
rollback_document={
    "services":{service_name:rollback_service},
    "volumes":volumes,
    "networks":rollback_networks,
}
with open(rollback_path,"w",encoding="utf-8") as output:
    json.dump(rollback_document,output,separators=(",",":"))

# The previous SQLite deployment pins its datasource in command-line
# arguments.  Spring gives those arguments higher precedence than deployment
# configuration, so omit database-related options only from the PostgreSQL
# candidate.  The rollback document above intentionally retains the original
# command unchanged.
database_option_prefixes=(
    "--dynamic.data-source-map",
    "--dynamic.primary",
    "--app.database.",
    "--spring.datasource",
    "--spring.flyway",
)
service["command"]=[
    argument for argument in original_command
    if not any(argument.startswith(prefix) for prefix in database_option_prefixes)
]

# The database starter combines duplicate map entries from property sources
# instead of replacing the classpath values.  Overlay its source file itself;
# the target-generated file is owned by the rootless Docker account and never
# enters the repository or operation output.
service["volumes"].append({
    "type":"bind",
    "source":runtime_data_source,
    "target":"/app/exploded/BOOT-INF/classes/data-source.properties",
    "read_only":True,
})
service["environment"]=environment
service["networks"]=["default","postgres_provider"]
document={
    "services":{service_name:service},
    "volumes":volumes,
    "networks":{"postgres_provider":{"external":True,"name":postgres_network}},
}
fd,path=tempfile.mkstemp(dir=os.path.dirname(compose_path),prefix="compose.",suffix=".tmp")
with os.fdopen(fd,"w",encoding="utf-8") as output:
    json.dump(document,output,separators=(",",":"))
os.replace(path,compose_path)
PY
compose_args=(--project-name "${project_name}" --file "${compose_file}")
rollback_compose_args=(--project-name "${project_name}" --file "${rollback_compose_file}")

rollback_required=false
rollback_app() {
  local status=$?
  trap - EXIT TERM INT
  if [[ "${rollback_required}" == true ]]; then
    mapfile -t rollback_containers < <(docker ps --filter "label=com.docker.compose.project=${project_name}" --filter "label=com.docker.compose.service=${service_name}" --filter "ancestor=${rollback_ref}" --format '{{.ID}}')
    if (( ${#rollback_containers[@]} == 1 )); then
      echo "ROLLBACK: preserved running image ${rollback_ref} after start failure" >&2
    else
      echo "ROLLBACK: restoring image ${rollback_ref} after start failure" >&2
      docker compose --project-directory "${compose_workdir}" "${rollback_compose_args[@]}" up --detach --no-deps --no-build --force-recreate "${service_name}" || true
    fi
  fi
  rm -rf "${tmp}"
  exit "${status}"
}
trap rollback_app EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

# A failed candidate and the abandoned project-local PostgreSQL container can
# Leave containers, volumes, PostgreSQL roles and tables untouched during compilation.
base_url="http://127.0.0.1:${service_port}/dynamic-api"
# Management API helper.  Every failure exits non-zero with a marker naming the
# operation: ORDER_* operations use the ORDER_API_ prefix, the others MANAGER_API_.
#   <prefix>_TRANSPORT_ERROR op=<label> curl_exit=<n>   curl failed (no HTTP reply)
#   <label>_HTTP_ERROR: status=<n>                       HTTP status is not 200
#   <prefix>_PARSE_ERROR op=<label>                      body is not a JSON object
#   <label>_API_ERROR: code=<n>                          wrapper code is not 200
# The `|| curl_exit=$?` keeps `set -e` from ending the script inside the command
# substitution before the transport marker is printed.
api() {
  local label="$1" output="$2" status curl_exit=0 prefix=MANAGER_API body=""
  shift 2
  [[ "${label}" == ORDER_* ]] && prefix=ORDER_API
  rm -f "${output}"
  status="$(curl --silent --show-error --output "${output}" --write-out '%{http_code}' "$@")" || curl_exit=$?
  if (( curl_exit != 0 )); then
    echo "${prefix}_TRANSPORT_ERROR op=${label} curl_exit=${curl_exit} status=${status:-none}" >&2
    exit 22
  fi
  if [[ "${status}" != 200 ]]; then
    [[ -f "${output}" ]] && body="$(head -c 2000 "${output}")"
    echo "${label}_HTTP_ERROR: status=${status} body=${body}" >&2
    exit 20
  fi
  local parse_exit=0
  python3 - "${output}" "${label}" "${prefix}" <<'PY' || parse_exit=$?
import json,sys
path,label,prefix=sys.argv[1:4]
try:
    with open(path,encoding="utf-8") as stream:
        d=json.load(stream)
except (OSError,ValueError) as error:
    print(f"{prefix}_PARSE_ERROR op={label} error={type(error).__name__}: {error}",file=sys.stderr)
    raise SystemExit(23)
if not isinstance(d,dict):
    print(f"{prefix}_PARSE_ERROR op={label} error=body is not a JSON object",file=sys.stderr)
    raise SystemExit(23)
if d.get("code") != 200:
    print(f"{label}_API_ERROR: code={d.get('code')} message={d.get('message')}",file=sys.stderr)
    raise SystemExit(19)
PY
  if (( parse_exit != 0 )); then
    # A crash of the checker itself (any other code) is still reported per step.
    (( parse_exit == 19 || parse_exit == 23 )) || echo "${prefix}_PARSE_ERROR op=${label} checker_exit=${parse_exit}" >&2
    exit "${parse_exit}"
  fi
}

if [[ "${reuse_candidate}" != true ]]; then
if ! command -v java >/dev/null 2>&1 || ! java -version 2>&1 | head -n 1 | grep -Eq 'version "17[.]'; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openjdk-17-jdk-headless
fi
if ! command -v mvn >/dev/null 2>&1; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq maven
fi
if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nodejs npm
fi
if ! command -v curl >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl unzip
fi
if [[ ! -x "${gradle_home}/bin/gradle" ]]; then
  mkdir -p "${state_dir}/tools"
  curl --fail --location --retry 3 --output "${tmp}/gradle.zip" "https://services.gradle.org/distributions/gradle-${gradle_version}-bin.zip"
  unzip -q "${tmp}/gradle.zip" -d "${state_dir}/tools"
fi

echo "ORDER_JAR_BUILD_START"
if ! "${gradle_home}/bin/gradle" --no-daemon -p "${order_project}" clean jar; then
  echo "ORDER_JAR_BUILD_FAILED" >&2
  exit 28
fi
[[ -s "${order_jar}" ]] || { echo "ORDER_JAR_MISSING: ${order_jar}" >&2; exit 29; }
if ! jar tf "${order_jar}" > "${tmp}/order-jar-entries.txt"; then
  echo "ORDER_JAR_LIST_FAILED" >&2
  exit 30
fi
grep -Fxq 'com/sample/order/webservice/impl/OrderWebServiceImpl.class' "${tmp}/order-jar-entries.txt" \
  || { echo "ORDER_JAR_CLASS_MISSING" >&2; exit 31; }
if grep -Eq '^(BOOT-INF/|com/dynamicapi/)' "${tmp}/order-jar-entries.txt"; then
  echo "ORDER_JAR_INVALID_CONTENT" >&2
  exit 32
fi
echo "ORDER_JAR_BUILT: ${order_jar}"

# Build the static management UI with the target's Linux Node.js, because the
# repository Gradle task references the bundled Windows npm.cmd.  The copy is
# only a build artifact in this delivered source tree.
test -s nextjs-dynamic-api-manager/package-lock.json
(cd nextjs-dynamic-api-manager && npm ci --no-audit --no-fund && NODE_ENV=production npm run build)
test -s nextjs-dynamic-api-manager/out/index.html
rm -rf backend/src/main/resources/static
mkdir -p backend/src/main/resources/static
cp -a nextjs-dynamic-api-manager/out/. backend/src/main/resources/static/
# Match the product's copyNextjsBuild contract for exported page directories.
for page in nextjs-dynamic-api-manager/out/*/index.html; do
  [[ -f "${page}" ]] || continue
  name="${page%/index.html}"
  name="${name##*/}"
  cp -p -- "${page}" "backend/src/main/resources/static/${name}.html"
done
mkdir -p backend/src/main/resources/static/_ai-team
printf '%s\n' "$source_fingerprint" > backend/src/main/resources/static/_ai-team/source.json
test -s backend/src/main/resources/static/wsdl.html

# The delivered source tree is an operation-scoped copy.  Once the static
# assets are copied, its frontend dependencies and export are disposable and
# would otherwise compete with rootless Docker for the small sandbox disk.
rm -rf nextjs-dynamic-api-manager/node_modules nextjs-dynamic-api-manager/out


# Build the manager from this delivered source.  Run the resulting archive as
# an exploded classpath so the existing JDBC library receives ordinary file:
# resources rather than Spring Boot's nested: URLs for SQL files.
"${gradle_home}/bin/gradle" --no-daemon -p backend clean bootJar \
  -x installNextjs -x buildNextjs -x cleanStatic -x copyNextjsBuild -x buildFrontend
test -s backend/build/libs/backend-0.0.1-SNAPSHOT.jar
candidate_image_id="$(docker image inspect --format '{{.Id}}' "${image_ref}" 2>/dev/null || true)"
if [[ -n "${candidate_image_id}" && "${candidate_image_id}" != "${old_image_id}" ]]; then
  # Reclaim only this project's unused failed candidate.  Never prune shared
  # builder state, other project images, or any named data volume.
  docker image rm "${image_ref}" >/dev/null
fi
mkdir -p "${tmp}/image/exploded"
unzip -oq backend/build/libs/backend-0.0.1-SNAPSHOT.jar -d "${tmp}/image/exploded"
cat > "${tmp}/image/Dockerfile" <<'DOCKERFILE'
FROM dynamic-api-sandbox:rollback-preview
WORKDIR /app
RUN mkdir -p /data/sqlite /data/jars /data/logs /data/wsdl
COPY exploded/ /app/exploded/
EXPOSE 8080
ENTRYPOINT ["java","-cp","/app/exploded/BOOT-INF/classes:/app/exploded/BOOT-INF/lib/*","com.dynamicapi.Application"]
DOCKERFILE
docker build --tag "${image_ref}" "${tmp}/image"
fi
api controllers_before "${tmp}/controllers-before.json" "${base_url}/api/getControllers"
# Snapshot the existing company RESTful Mocks before any container change.  The
# list API filters by serviceType, so serviceType is fixed by the request and
# recorded with each row for the before/after comparison below.
company_mock_query='{"publishUri":"company","serviceType":"RESTFUL"}'
api company_mocks_before "${tmp}/company-mocks-before.json" --request POST --header 'Content-Type: application/json' \
  --data "${company_mock_query}" "${base_url}/common/getResponseList"
if ! python3 - "${tmp}/company-mocks-before.json" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
if not rows:
    raise SystemExit("COMPANY_MOCKS_MISSING_BEFORE: no company RESTFUL Mock exists before deployment")
print(f"COMPANY_MOCKS_BEFORE count={len(rows)}")
PY
then
  echo "COMPANY_MOCKS_MISSING_BEFORE" >&2
  exit 41
fi
# Verify the rollback definition before arming rollback, so an incomplete
# definition is rejected without ever recreating the running container.
if ! python3 - "${tmp}/container-inspect.json" "${rollback_compose_file}" "${service_name}" <<'PY'
import json,sys

source=json.load(open(sys.argv[1],encoding="utf-8"))[0]
document=json.load(open(sys.argv[2],encoding="utf-8"))
service_name=sys.argv[3]
service=document.get("services",{}).get(service_name,{})

expected_mounts=[]
for mount in source.get("Mounts") or []:
    mount_type=mount.get("Type")
    if mount_type not in ("volume","bind"):
        continue
    mount_source=(mount.get("Name") or mount.get("Source")) if mount_type == "volume" else mount.get("Source")
    expected_mounts.append((mount_type,mount_source,mount.get("Destination"),not mount.get("RW",True)))

actual_mounts=[]
volume_definitions=document.get("volumes") or {}
for mount in service.get("volumes") or []:
    mount_type=mount.get("type")
    mount_source=mount.get("source")
    if mount_type == "volume":
        mount_source=(volume_definitions.get(mount_source) or {}).get("name")
    actual_mounts.append((mount_type,mount_source,mount.get("target"),bool(mount.get("read_only",False))))

expected_networks=sorted(((source.get("NetworkSettings") or {}).get("Networks") or {}).keys())
network_definitions=document.get("networks") or {}
actual_networks=sorted((network_definitions.get(key) or {}).get("name") for key in service.get("networks") or [])
if sorted(expected_mounts) != sorted(actual_mounts) or expected_networks != actual_networks:
    raise SystemExit("ROLLBACK_DEFINITION_INCOMPLETE")
print(f"ROLLBACK_DEFINITION_VERIFIED mounts={len(actual_mounts)} networks={','.join(actual_networks)}")
PY
then
  echo "ROLLBACK_DEFINITION_INCOMPLETE" >&2
  exit 27
fi
rollback_required=true
docker compose --project-directory "${compose_workdir}" "${compose_args[@]}" up --detach --no-deps --no-build --force-recreate "${service_name}"

mapfile -t containers < <(docker ps -a --filter "label=com.docker.compose.project=${project_name}" --filter "label=com.docker.compose.service=${service_name}" --format '{{.ID}}')
(( ${#containers[@]} == 1 )) || { echo "REBUILT_CONTAINER_NOT_UNIQUE: found ${#containers[@]}" >&2; exit 16; }
container_id="${containers[0]}"
mapfile -t rebuilt_volumes < <(docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Name}}{{end}}{{end}}' "${container_id}")
[[ "$(printf '%s\n' "${volumes[@]}" | sort)" == "$(printf '%s\n' "${rebuilt_volumes[@]}" | sort)" ]] || { echo "NAMED_VOLUMES_CHANGED" >&2; exit 17; }
ready=false
for _ in $(seq 1 90); do
  if curl --silent --fail --output /dev/null "${base_url}/api/getControllers"; then ready=true; break; fi
  [[ "$(docker inspect --format '{{.State.Running}}' "${container_id}" 2>/dev/null || true)" == true ]] || break
  sleep 2
done
if [[ "${ready}" != true ]]; then
  echo "candidate_application_state:" >&2
  docker inspect --format 'running={{.State.Running}} exit_code={{.State.ExitCode}} error={{json .State.Error}}' "${container_id}" >&2 || true
  echo "candidate_startup_failures:" >&2
  docker logs "${container_id}" 2>&1 \
    | grep -iE 'APPLICATION FAILED|Caused by:|Flyway|Migration|SQL State|ERROR|Exception encountered during context initialization|Database:|jdbc:(sqlite|postgresql)' \
    | tail -n 20 >&2 || true
  echo "REBUILT_MANAGER_NOT_READY" >&2
  exit 18
fi

api controllers_after "${tmp}/controllers-after.json" "${base_url}/api/getControllers"
python3 - "${tmp}/controllers-before.json" "${tmp}/controllers-after.json" <<'CHECK'
import json, sys
def state(path):
    rows = json.load(open(path)).get("data") or []
    return sorted(tuple(str(row.get(key)) for key in ("id","publishUri","classPath","isActive","jarFileId")) for row in rows)
before, after = map(state,sys.argv[1:])
if before != after:
    raise SystemExit("CONTROLLER_STATE_CHANGED")
print(f"CONTROLLERS_PRESERVED count={len(after)}")
CHECK

api company_mocks_after "${tmp}/company-mocks-after.json" --request POST --header 'Content-Type: application/json' \
  --data "${company_mock_query}" "${base_url}/common/getResponseList"
if ! python3 - "${tmp}/company-mocks-before.json" "${tmp}/company-mocks-after.json" <<'CHECK'
import json, sys
FIELDS = ("id","publishUri","method","condition","responseContent","serviceType","isActive")
def state(path):
    rows = json.load(open(path,encoding="utf-8")).get("data") or []
    result = {}
    for row in rows:
        if not isinstance(row, dict) or row.get("id") in (None, "") or row.get("id") in result:
            raise SystemExit(f"COMPANY_MOCK_STATE_CHANGED: invalid or duplicate id in {path}: {row}")
        # The response DTO omits serviceType; the request filter fixes it.
        if row.get("serviceType", "RESTFUL") != "RESTFUL":
            raise SystemExit(f"COMPANY_MOCK_STATE_CHANGED: unexpected serviceType {row}")
        item = dict(row, serviceType="RESTFUL")
        result[item["id"]] = (tuple(json.dumps(item.get(key), sort_keys=True) for key in FIELDS),
                              json.dumps(item, sort_keys=True))
    return result
before, after = map(state, sys.argv[1:])
if not before:
    raise SystemExit("COMPANY_MOCK_STATE_CHANGED: no company Mock recorded before deployment")
if before != after:
    missing = sorted(set(before) - set(after))
    added = sorted(set(after) - set(before))
    changed = sorted(key for key in set(before) & set(after) if before[key] != after[key])
    raise SystemExit(f"COMPANY_MOCK_STATE_CHANGED: missing={missing} added={added} changed={changed}")
print(f"COMPANY_MOCKS_PRESERVED count={len(after)}")
CHECK
then
  echo "COMPANY_MOCK_STATE_CHANGED" >&2
  exit 42
fi

# Add the SOAP example only after the candidate is ready and all existing
# RESTful registrations have been proved unchanged.  Existing records are
# reused only when every immutable field and the uploaded JAR digest match.
# The steps live in prepare-order.sh so the pinned E2E runner can exercise the
# same code against a disposable fixture; its non-zero exit code propagates
# here and keeps the rollback trap armed.
ORDER_BASE_URL="${base_url}" ORDER_JAR="${order_jar}" ORDER_APP_CONTAINER="${container_id}" \
ORDER_PG_CONTAINER="${postgres_provider_id}" ORDER_PG_USER="${POSTGRES_USER}" ORDER_PG_DB="${POSTGRES_DB}" \
ORDER_PG_PASSWORD="${POSTGRES_PASSWORD}" bash ai-team-sandbox/prepare-order.sh

for suffix in /wsdl /wsdl/; do
  status="$(curl --silent --show-error --output "${tmp}/wsdl.html" --write-out '%{http_code}' "${base_url}${suffix}")"
  [[ "${status}" == 200 ]] && grep -q '<html' "${tmp}/wsdl.html" || { echo "WSDL_ROUTE_FAILED: ${suffix} HTTP ${status}" >&2; exit 21; }
  printf 'WSDL_ROUTE_PASS %s HTTP %s\n' "${suffix}" "${status}"
done
rollback_required=false
trap - EXIT TERM INT
rm -rf "${tmp}"
echo "STARTED: source_job=${AI_TEAM_OPERATION_ID:?} database=postgresql volumes_preserved=true"
