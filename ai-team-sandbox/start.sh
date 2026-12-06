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

# Gradle writes fresh ZIP entry timestamps on every `jar` run, so the SHA-256 of
# the whole archive differs between builds of identical source and would make
# a second deployment of the same commit look like a conflicting JAR.  Compare
# a content digest instead: take every file entry (directory entries carry no
# content), sort by entry name, hash each entry's decompressed bytes, and hash
# the "name NUL entry-sha256 LF" lines into one SHA-256.  META-INF/MANIFEST.MF
# is kept because the plain JAR manifest has no build timestamp.  Duplicate
# entry names or an unreadable archive fail instead of producing a digest.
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
if ! order_jar_digest="$(jar_content_digest "${order_jar}")"; then
  echo "ORDER_JAR_DIGEST_FAILED: ${order_jar}" >&2
  exit 36
fi
echo "ORDER_JAR_READY: content_sha256=${order_jar_digest}"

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

# Add the SOAP example only after the candidate is ready and all existing
# RESTful registrations have been proved unchanged.  Existing records are
# reused only when every immutable field and the uploaded JAR digest match.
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
  # copy jar.file.dir (/data/jars) out of the container, digest every stored
  # JAR with the same content algorithm, and look the matching file names up
  # in JAR_FILE with a read-only query.  A match is reusable only when its row
  # is unused (STATUS='I') and no Endpoint or controller references it.
  #   0 reusable -> upload once; 1 -> reuse it; more than 1 -> ORDER_JAR_AMBIGUOUS.
  # Nothing is deleted, disabled or overwritten on any path.
  mkdir -p "${tmp}/stored-jars"
  if ! docker cp "${container_id}:/data/jars/." "${tmp}/stored-jars/"; then
    echo "ORDER_JAR_STORE_UNREADABLE: cannot copy /data/jars from ${container_id}" >&2
    exit 37
  fi
  mapfile -t stored_order_jars < <(python3 - "${tmp}/stored-jars" "${order_jar_digest}" <<'PY'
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
  )
  order_jar_id=""
  order_jar_name=""
  if (( ${#stored_order_jars[@]} > 0 )); then
    name_list="$(printf "'%s'," "${stored_order_jars[@]}")"
    name_list="${name_list%,}"
    jar_lookup_sql="SELECT j.name, j.id, j.status, (SELECT count(*) FROM endpoint e WHERE e.jar_file_id=j.id)+(SELECT count(*) FROM controller c WHERE c.jar_file_id=j.id) FROM jar_file j WHERE j.name IN (${name_list}) ORDER BY j.name"
    if ! jar_rows="$(printf '%s\n' "${POSTGRES_PASSWORD}" | docker exec -i "${postgres_provider_id}" sh -c 'IFS= read -r PGPASSWORD; export PGPASSWORD; psql -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$1" -d "$2" -Atq -c "$3"' sh "${POSTGRES_USER}" "${POSTGRES_DB}" "${jar_lookup_sql}")"; then
      echo "ORDER_JAR_LOOKUP_FAILED: read-only JAR_FILE query failed" >&2
      exit 38
    fi
    mapfile -t reusable_order_jars < <(printf '%s\n' "${jar_rows}" | awk -F'|' 'NF==4 && $3=="I" && $4=="0" {print $2" "$1}')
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
    read -r order_jar_id order_jar_name < <(python3 - "${tmp}/order-upload.json" <<'PY'
import json,sys
data=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or {}
jar_id,jar_name=data.get("jarFileId"),data.get("jarFileName")
if not jar_id or not jar_name:
    raise SystemExit("ORDER_JAR_UPLOAD_RESPONSE_INVALID")
print(jar_id,jar_name)
PY
    )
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
read -r order_endpoint_active order_jar_id order_jar_name < <(python3 - "${tmp}/order-endpoint-state.json" <<'PY'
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
)
# Copy the stored JAR out of the container (no unzip/python is assumed there) and digest
# it with the same algorithm.  A missing file, unreadable archive or different
# content digest is a conflict; nothing is overwritten, deleted or disabled.
[[ "${order_jar_name}" != */* && "${order_jar_name}" != .* ]] \
  || { echo "ORDER_ENDPOINT_CONFLICT: invalid jarFileName=${order_jar_name}" >&2; exit 34; }
if ! docker cp "${container_id}:/data/jars/${order_jar_name}" "${tmp}/container-order.jar" \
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
python3 - "${tmp}/order-mocks.json" "${tmp}/order-mock-actions.json" "${order_get_response}" "${order_status_response}" <<'PY'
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
while IFS=$'\t' read -r action value response; do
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
done < <(python3 - "${tmp}/order-mock-actions.json" <<'PY'
import json,sys
for item in json.load(open(sys.argv[1],encoding="utf-8")):
    if item["action"]=="create": print("create",item["method"],item["responseContent"],sep="\t")
    else: print("enable",item.get("id") or "",item["method"],sep="\t")
PY
)

# Newly created responses are disabled by contract, so query again and enable
# them by the server-assigned IDs.  The final read is the source of truth.
api ORDER_MOCKS_AFTER_CREATE "${tmp}/order-mocks-after-create.json" --request POST --header 'Content-Type: application/json' \
  --data '{"publishUri":"order","serviceType":"ENDPOINT"}' "${base_url}/common/getResponseList"
mapfile -t order_mock_ids < <(python3 - "${tmp}/order-mocks-after-create.json" "${order_get_response}" "${order_status_response}" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1],encoding="utf-8")).get("data") or []
expected={("getOrder","A001"):sys.argv[2],("getOrderStatus","A001"):sys.argv[3]}
for key,response in expected.items():
    xs=[row for row in rows if (row.get("method"),row.get("condition"))==key]
    if len(xs)!=1 or xs[0].get("responseContent")!=response or not xs[0].get("id"):
        raise SystemExit(f"ORDER_MOCK_CONFLICT: key={key} rows={xs}")
    if xs[0].get("isActive") is not True: print(xs[0]["id"])
PY
)
for mock_id in "${order_mock_ids[@]}"; do
  api ORDER_MOCK_ENABLE "${tmp}/order-mock-enable-${mock_id}.json" "${base_url}/common/switchResponse?id=${mock_id}&isActive=true"
done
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

for suffix in /wsdl /wsdl/; do
  status="$(curl --silent --show-error --output "${tmp}/wsdl.html" --write-out '%{http_code}' "${base_url}${suffix}")"
  [[ "${status}" == 200 ]] && grep -q '<html' "${tmp}/wsdl.html" || { echo "WSDL_ROUTE_FAILED: ${suffix} HTTP ${status}" >&2; exit 21; }
  printf 'WSDL_ROUTE_PASS %s HTTP %s\n' "${suffix}" "${status}"
done
rollback_required=false
trap - EXIT TERM INT
rm -rf "${tmp}"
echo "STARTED: source_job=${AI_TEAM_OPERATION_ID:?} database=postgresql volumes_preserved=true"
