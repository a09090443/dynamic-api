---
id: deployment
title: 8. 部署、設定與運維
description: '建置流程（前端建置串進 processResources）、部署步驟、組態管理、監控與日誌、備份與還原。'
sidebar_label: 8. 部署、設定與運維
---

# 8. 部署、設定與運維

## 8.1 建置流程

`backend/build.gradle` 把前端建置串進 `processResources`：

```mermaid
flowchart LR
    A[installNextjs<br/>npm install] --> B[buildNextjs<br/>NODE_ENV=production<br/>npm run build]
    C[cleanStatic<br/>刪除 resources/static] --> D
    B --> D[copyNextjsBuild<br/>out/ → resources/static<br/>page/index.html → page.html]
    D --> E[buildFrontend]
    E --> F[processResources]
    F --> G[bootRun / bootJar]
    H[forceUpdateProperties<br/>*_env.properties → 正式檔名] --> I[bootJar]
    G --> I
```

| 任務 | 說明 |
|---|---|
| `installNextjs`、`buildNextjs` | 使用 `tools/node-v22.20.0-win-x64/npm.cmd`，把該目錄加到 `PATH` |
| `copyNextjsBuild` | 複製後把 `endpoint`、`restful`、`response`、`test-api`、`about`、`wsdl` 的 `index.html` 另存為 `{page}.html`。`SpaController` 先讀 `static/{page}.html`，不存在時改讀 `static/{page}/index.html`，兩者都沒有才回 404；因此略過此任務、直接複製 Next.js `out/` 的部署方式也能開啟各頁 |
| `forceUpdateProperties` | 依 `-Penv`（預設 `dev`）把 `resources_{env}.properties`、`data-source_{env}.properties` 寫到 `build/resources/main/` 的正式檔名，並刪除其他環境檔 |
| `bootJar` | `duplicatesStrategy = INCLUDE` |

目前 `installNextjs` 與 `buildNextjs` 是未宣告輸入與輸出的 `Exec` 任務，每次進入此任務鏈都會再次執行，不會因為前端原始碼未變更而略過。`cleanStatic` 也會刪除既有靜態資源，再由 `copyNextjsBuild` 複製。此流程同樣影響需要 `processResources` 的 `build` 與 `test`。僅開發或測試後端時可加上 `-x buildFrontend`，但內嵌前端不會更新；詳見 [建置緩慢排查](../guide/troubleshooting.md#vs-code-或-gradle-建置緩慢)。

### 部署步驟

VS Code 另提供 **Dynamic API：前端**（`node-terminal`）與 **Dynamic API：前後端**（compound）啟動設定。前端固定使用 port 3000，啟動環境傳入本機後端網址；依賴安裝為獨立 task，不會在每次 F5 重跑。操作方式見 [安裝與啟動](../guide/installation.md#從-vs-code-啟動前端或前後端)。

本機也可透過 `.vscode/launch.json` 的 **Dynamic API：後端** 直接啟動 `com.dynamicapi.Application`；這條路徑由 Java 擴充套件處理，不會觸發 Gradle 前端建置或 `bootJar` 的環境設定覆寫。JDK 路徑與操作步驟見 [安裝與啟動](../guide/installation.md#vs-code-執行與偵錯後端)。

```powershell
cd backend
.\gradlew.bat clean bootJar -Penv=pro
# 產物：build\libs\backend-0.0.1-SNAPSHOT.jar
```

在目標主機：

1. 安裝 JDK 17 以上。
2. 建立 SQLite、JAR、日誌所需目錄（依 properties）。若選用 PostgreSQL（可選，12 以上，尚未實機驗證），改為事先建立資料庫與具建表權限的帳號，並依 [切換到 PostgreSQL](../guide/configuration.md#切換到-postgresql可選) 整組修改 `data-source_{env}.properties`；預設仍為 SQLite。
3. `java -jar backend-0.0.1-SNAPSHOT.jar`
4. 開啟 `http://{host}:8080/dynamic-api/`。

升級時直接替換 JAR 並重啟；資料庫由 Flyway 自動遷移，已啟用的服務自動恢復。

目前沒有 CI/CD 設定。

### Docker Compose

`backend/Dockerfile` 採單階段封裝，需先在主機產生 `build/libs/backend-0.0.1-SNAPSHOT.jar`：

```powershell
cd backend
.\gradlew.bat clean bootJar -Penv=pro
docker compose up --build -d
```

非 Windows 主機的 Gradle 前端任務無法執行，建立 JAR 時須加 `-x buildFrontend`。除非先手動建置前端並複製到 `backend/src/main/resources/static/`，否則該 JAR 不含最新的管理介面；容器本身不負責建置前端。

Compose 透過接在 `java -jar` 後的命令列參數覆寫下列路徑。命令列屬性的優先序高於 `db-spring-boot-starter` 以 `@PropertySource` 載入的預設資料來源設定：

| 用途 | 設定鍵與容器路徑 | 具名 volume |
|---|---|---|
| SQLite | `dynamic.data-source-map[webservice].url=jdbc:sqlite:/data/sqlite/webservice.db` | `sqlite-data` → `/data/sqlite` |
| 上傳 JAR | `jar.file.dir=/data/jars/` | `uploaded-jars` → `/data/jars` |
| 日誌 | `log.base=/data/logs` | `application-logs` → `/data/logs` |

Dockerfile 在應用啟動前建立三個掛載點。`docker compose down` 不會刪除具名 volume；`docker compose down -v` 會永久刪除資料庫、上傳 JAR 與日誌，清理前須先備份 SQLite 與 JAR volume。升級或回滾映像時保留原 volume，回滾前先備份資料庫，避免新版 Flyway 遷移後的資料庫與舊版程式不相容。

系統未提供認證，只能部署在受信任的內部網路。Compose 尚未配置健康檢查；啟動後應呼叫 `GET /dynamic-api/ws/getEndpoints` 驗證應用與資料庫，不可只以容器程序仍在執行判定服務健康。

## 8.2 組態管理

| 類別 | 位置 | 說明 |
|---|---|---|
| 應用設定 | `application.yml` | 打包在 JAR 內；可用 `--server.port=9090` 等命令列參數或外部 `application.yml` 覆寫 |
| 環境差異 | `resources_{env}.properties`、`data-source_{env}.properties` | 建置時決定 |
| 資料庫選擇 | `data-source*.properties` 的 `app.database.dialect`、`app.database.flyway-locations` 與資料來源鍵 | 預設 SQLite；可選 PostgreSQL（`classpath:db.postgresql`），三份檔案鍵名一致 |
| 前端 | `.env.development`、`.env.production`、`.env.local` | 建置時嵌入 |

各設定鍵說明見 [使用者指南：設定參考](../guide/configuration.md)。

:::tip 執行期覆寫路徑
`jar.file.dir`、`log.base` 等屬性可用命令列覆寫，不必重新建置：

```bash
java -jar backend-0.0.1-SNAPSHOT.jar --jar.file.dir=/opt/dam/jars/ --log.base=/var/log/dam
```

資料來源設定由 `db-spring-boot-starter` 透過 `@PropertySource` 讀取 `data-source.properties`，再以 `@ConfigurationProperties(prefix = "dynamic")` 綁定。Spring Boot 命令列屬性的優先序較高，因此使用完整鍵 `--dynamic.data-source-map[webservice].url=...` 可以覆寫打包值；Docker Compose 即採用此方式。
:::

## 8.3 監控與紀錄

| 項目 | 說明 |
|---|---|
| 日誌 | `logback-spring.xml`：`{log.base}/{moduleName}.log`（全部）、`_err.log`（錯誤）、`_print.log`；依日期與大小輪替，封存於 `{log.base}/archive/` |
| 即時日誌 | `GET /common/logs/stream`（SSE） |
| 健康檢查 | 引入了 Actuator，但 `exposure.include` 只列出 `custom-api-mappings`，`/actuator/health` 預設不對外開放。可改為 `health,show-mappings` |
| 指標 | 未設定 |
| 關鍵日誌訊息 | `Web Service 註冊服務:{bean}, 對應 URI:{uri}`（成功）、`… 註冊服務 … 失敗`、`Controller 註冊服務:{uri}, 失敗` |

## 8.4 備份與還原

| 對象 | 方式 |
|---|---|
| SQLite 檔 | 停機時直接複製；線上可用 `sqlite3 db ".backup file"` |
| PostgreSQL（選用時） | 使用 `pg_dump` 匯出、`pg_restore`／`psql` 還原 |
| JAR 目錄 | 複製整個 `jar.file.dir` |
| 日誌目錄 | 依保存需求複製整個 `log.base`；還原服務本身不依賴日誌 |

資料庫（SQLite 檔或 PostgreSQL 資料庫）與 JAR 目錄需要**同時**備份，否則 `JAR_FILE` 記錄與實體檔案可能對不上。


## 沙箱瀏覽器驗收 Runner

管理者可在隔離沙箱部署本次提交後，執行已釘選 SHA-256 的 `qa/sandbox-e2e.sh`。透過協調器的 sandbox-e2e 操作，執行器會從同一提交封裝 Runner，並傳入 `AI_TEAM_E2E_EXPECTED_HEAD`。

`ai-team-sandbox/start.sh` 沿用已保存的 PostgreSQL 設定與容器契約。替換容器前，腳本會以管理 API 記下既有資料的部署前狀態：`GET /api/getControllers` 的 RESTful 服務清單，以及 `POST /common/getResponseList`（`{"publishUri":"company","serviceType":"RESTFUL"}`）的 company Mock 清單。部署前查不到任何 company Mock 時，以 `COMPANY_MOCKS_MISSING_BEFORE` 及結束碼 41 中止，不會當成通過。候選容器就緒後再查一次並比對：RESTful 服務比對 `id`、`publishUri`、`classPath`、`isActive`、`jarFileId`，一致時輸出 `CONTROLLERS_PRESERVED count=<數量>`；company Mock 逐筆比對 `id`、`publishUri`、`method`、`condition`、`responseContent`、`serviceType`（回應不含此欄，由查詢條件固定為 `RESTFUL`）與 `isActive`，以及整筆回應內容，筆數與每筆都一致時輸出 `COMPANY_MOCKS_PRESERVED count=<數量>`，否則輸出 `COMPANY_MOCK_STATE_CHANGED` 並以結束碼 42 失敗、觸發映像回復。候選容器替換前，腳本會從現行容器的 inspect 結果重建回復定義，完整保留 named volumes、bind mounts（含唯讀屬性）、所有連接網路與原 command。腳本會先比對回復定義與 inspect 結果；不一致時以 `ROLLBACK_DEFINITION_INCOMPLETE` 在替換前中止，一致時才輸出 `ROLLBACK_DEFINITION_VERIFIED mounts=<數量> networks=<網路清單>`。這項替換前檢查不等於已實際演練「替換後失敗→回復」。

每次部署也會從 `endpoints/order-endpoint` 建置 `order-endpoint-1.0-plain.jar`，檢查實作類別位於 JAR 根目錄且沒有 `BOOT-INF/` 或 `com/dynamicapi/`，再以管理 API 冪等準備沙箱的 SOAP 範例：

| 項目 | 值 |
|---|---|
| Publish URI | `order` |
| Bean 名稱 | `orderWebServiceImpl` |
| 實作類別 | `com.sample.order.webservice.impl.OrderWebServiceImpl` |
| WSDL | `{沙箱入口}/dynamic-api/webservice/order?wsdl` |
| Mock | `getOrder`／`A001`、`getOrderStatus`／`A001`（管理 API 的 `serviceType` 為 `ENDPOINT`） |

新建 Endpoint 與 Mock 後，腳本會明確啟用並重新查詢，只有唯一一筆且欄位、內容與狀態完全相符才算完成。已存在的 `order` 資料只有在欄位與 JAR 內容摘要完全相符時才會重用；重複、內容衝突或 JAR 內容不同時會中止，不覆寫既有資料。Gradle 每次打包都會寫入新的 ZIP 時間戳記，整個 JAR 檔的 SHA-256 每次都不同，所以不能拿來比對。JAR 內容摘要的算法是：列出所有檔案 entry（目錄 entry 沒有內容，不列入；`META-INF/MANIFEST.MF` 不含建置時間，照常列入），依 entry 名稱排序，各自計算解壓後內容的 SHA-256，再把每筆「名稱、NUL、該 entry 的 SHA-256、換行」依序合併計算一個總 SHA-256。本機剛建好的 JAR 與容器內 `/data/jars/{jarFileName}`（以 `docker exec … cat` 讀出）用同一算法比對；容器內缺檔、無法讀取或摘要不同時，以 `ORDER_ENDPOINT_CONFLICT` 及結束碼 34 中止。部署輸出的 `ORDER_JAR_READY` 會顯示 `content_sha256`。

上述準備步驟（JAR 摘要、接續、上傳、Endpoint 與 Mock 的建立與啟用）放在獨立腳本 `ai-team-sandbox/prepare-order.sh`。`start.sh` 在確認既有 RESTful 服務未變動後呼叫它，並傳入 `ORDER_BASE_URL`、`ORDER_JAR`、`ORDER_APP_CONTAINER`，以及 PostgreSQL 容器、帳號、資料庫和密碼（`ORDER_PG_*`）。腳本以非零結束時，`start.sh` 會以同一個結束碼失敗並觸發映像回復。缺少輸入時輸出 `ORDER_PREPARE_INPUT_INVALID`（結束碼 40）。驗收 Runner 也會對暫存的 fixture 實例執行同一份腳本，見下一節。沙箱健康檢查會驗證 Endpoint、兩筆 Mock、WSDL namespace 與兩個 operation，並實際呼叫 `getOrder(A001)`、`getOrderStatus(A001)`，以及確認 `getOrder(B999)` 回傳 Server SOAP Fault（faultcode 的 QName local part 必須完全等於 `Server`，`NotServer` 不算通過）。每一項失敗都會記入失敗清單，全部檢查跑完後只要有任何失敗，就輸出 `HEALTH_FAILURES: …` 並以結束碼 16 結束，不會輸出 `HEALTHY`。

`health.sh` 預設檢查正式部署（容器、PostgreSQL、RESTful 服務與上述 SOAP 項目），行為不受下列模式影響。只有設定 `HEALTH_ORDER_BASE_URL`（必須是 `http://127.0.0.1:<port>/dynamic-api`，否則以結束碼 24 中止）時，才只對該位址執行 order SOAP 檢查；通過輸出 `HEALTHY: scope=order …`，失敗輸出 `HEALTH_FAILURES: <失敗項目>` 與 `HEALTH_ORDER_STATUS: …` 並以結束碼 16 結束。這個模式只給驗收 Runner 對暫存 fixture 使用。

這項保護不是資料庫交易：容器映像回復不會自動回復 PostgreSQL 或 JAR 目錄。若 JAR 上傳完成後、Endpoint 建立前中斷，會留下一份未被引用的 JAR。重跑時只要 `order` Endpoint 還不存在，腳本會先接續這份 JAR，不再上傳：

1. 以 `docker exec … tar` 串流取出容器內整個 `/data/jars`（具名 volume 與 tmpfs 都適用），用同一算法計算每個 `{UUID}.jar` 的內容摘要，找出與本次建置相同的檔案（無法讀取的其他 JAR 會略過）。
2. 以唯讀查詢在 PostgreSQL 的 `JAR_FILE` 找出這些檔名的資料列；只有 `STATUS='I'`（未使用）且沒有任何 Endpoint 或 RESTful 服務引用的才算可接續。部署輸出 `ORDER_JAR_STORED_CANDIDATES: content_match=<內容相符數> reusable=<可接續數>`。
3. 可接續恰好一份時輸出 `ORDER_JAR_REUSED: jarFileId=… jarFileName=…`，直接用它建立 Endpoint；沒有時才上傳並輸出 `ORDER_JAR_UPLOADED`；超過一份時以 `ORDER_JAR_AMBIGUOUS` 及結束碼 39 中止，需由人工確認要保留哪一份。
4. 建立 Endpoint 後仍會依前段取出 `/data/jars/{jarFileName}` 重新比對摘要，對不上時以 `ORDER_ENDPOINT_CONFLICT` 中止。

無法取出 `/data/jars` 時輸出 `ORDER_JAR_STORE_UNREADABLE`（結束碼 37），唯讀查詢失敗時輸出 `ORDER_JAR_LOOKUP_FAILED`（結束碼 38）。所有路徑都不會刪除、停用或覆寫既有 Endpoint、RESTful 服務、Mock 或 JAR。資料庫與 JAR 仍須依前節一起備份及還原。

管理 API 每一步都會檢查 HTTP 狀態與回應的 `code`，任一層失敗都以非零結束碼中止，並在標記中寫出步驟名稱（`prepare-order.sh` 的 `ORDER_*` 步驟用 `ORDER_API_` 前綴，`start.sh` 其他步驟用 `MANAGER_API_`）：

| 標記 | 結束碼 | 情況 |
|---|---|---|
| `ORDER_API_TRANSPORT_ERROR op=<步驟> curl_exit=<n>` | 22 | curl 傳輸失敗，沒有收到 HTTP 回應 |
| `<步驟>_HTTP_ERROR: status=<n>` | 20 | HTTP 狀態不是 200 |
| `ORDER_API_PARSE_ERROR op=<步驟>` | 23 | 回應本文不是 JSON 物件 |
| `<步驟>_API_ERROR: code=<n>` | 19 | 包裝的 `code` 不是 200 |

步驟名稱例如 `ORDER_JAR_UPLOAD`（上傳）、`ORDER_ENDPOINT_CREATE`（建立）、`ORDER_ENDPOINT_ENABLE`（啟用）、`ORDER_MOCK_getOrder_CREATE`、`ORDER_MOCK_ENABLE`。中斷後直接重跑部署即可接續，腳本只補齊缺少且不衝突的資料。

新增的部署指紋由 `qa/source-fingerprint.py` 計算建置輸入，放在實際服務的 `/dynamic-api/_ai-team/source.json`。Runner 必須先核對這份指紋與本次提交來源一致；不能僅相信版本文字或模型報告。

指紋相符後，Runner 把 `endpoints/order-endpoint`（不含 `build/`、`.gradle/`）複製到本次作業的暫存目錄，以 `start.sh` 下載的 Gradle 8.7 執行 `--offline --no-daemon clean jar`，不連網。建置記錄保存為 e2e-runs 目錄的 `order-jar-build.log`，產物複製為同目錄的 `order-endpoint-1.0-plain.jar`，entry 清單保存為 `order-jar-entries.txt`。Runner 對這同一份產物輸出 `E2E_ORDER_JAR_ARTIFACT`（路徑、SHA-256、entry 數）及 `E2E_ORDER_JAR_ENTRIES_BEGIN`／`END` 夾住的完整清單，再逐項輸出 `E2E_ORDER_JAR_ASSERT`：`com/sample/order/webservice/impl/OrderWebServiceImpl.class` 恰好 1 筆、`BOOT-INF/` 開頭 0 筆、`com/dynamicapi/` 開頭 0 筆。全部通過才輸出 `E2E_ORDER_JAR_PASS order-endpoint-1.0-plain.jar`；找不到 Gradle、離線建置失敗或任一斷言不符時以結束碼 17 中止。

Runner 直接以 Chromium 開啟已部署的管理介面，以真實清單 API 比對側欄筆數、頁面統計與各列識別，並做並行 API 查詢與反覆切頁。main 模式也會確認 `order` 列已啟用、Mock 筆數為 2，並以真實 WSDL 與 SOAP 請求驗證兩個 A001 成功回應及 B999 Fault。成功回應會解析 SOAP 1.1 Envelope，取出 Body 下唯一的回應元素，與管理 API 預設的 Mock 本文逐層比對元素名稱、namespace `http://order.sample.com/`、子欄位清單（缺欄位、多欄位或順序不同都失敗）與每個欄位值；不限定 SOAP 或回應元素的前綴寫法。B999 必須是 HTTP 500，Body 內為 SOAP Fault，`faultcode` 取 QName local part 後必須完全等於 `Server`（`NotServer` 失敗），`faultstring` 元素內容必須完全等於 `No active mock response: publishUri=order, method=getOrder, condition=B999`。沒有 page.route、API Mock 或 Next.js 本機預覽。

固定 3 筆 SOAP、4 筆 RESTful 及 RESTful 0 筆的邊界資料，使用沙箱內同一個 immutable 應用映像及獨立的暫存 PostgreSQL 容器驗證；不清空或改寫既有服務資料。零筆情境除了檢查側欄數字與無資料列，也要確認 RESTful 頁面標題及空清單訊息已顯示。暫存容器／網路由本次作業命名，結束時清除；既有截圖、各情境 JSON 與失敗紀錄仍留在目標的專案 e2e-runs 目錄。main、fixtures、zero 三份原始 JSON 也會在固定執行器 stdout 中逐份輸出，每份附上 SHA-256、預期 HEAD 與已核對的部署建置指紋，並遮蔽 URL 中可能出現的使用者資訊。這些隔離資料情境與主服務的唯讀驗證分開記錄。

zero 模式之後，Runner 在同一個暫存 fixture 實例執行 `ai-team-sandbox/prepare-order.sh` 的三個反例；主服務只被讀取（以 `docker exec … cat` 讀出 `order` Endpoint 正在使用的 JAR），不會寫入：

| 反例 | 做法 | 通過條件 |
|---|---|---|
| 上傳後中斷接續 | 先對 fixture 上傳同內容 JAR、不建立 Endpoint，再執行腳本 | 結束碼 0；輸出 `ORDER_JAR_REUSED`、`ORDER_MOCKS_READY`，沒有 `ORDER_JAR_UPLOADED`；fixture `/data/jars` 的 JAR 檔數與 `JAR_FILE` 筆數前後相同 |
| 傳輸失敗 | `ORDER_BASE_URL` 指向沒有服務的 `127.0.0.1:9` | 結束碼 22，輸出 `ORDER_API_TRANSPORT_ERROR op=<步驟>` |
| 回應無法解析 | 本機替身服務對所有請求回 HTTP 200 與非 JSON 本文 | 結束碼 23，輸出 `ORDER_API_PARSE_ERROR op=<步驟>` |

各反例的完整輸出會以 `ORDER_COUNTEREXAMPLE_LOG_BEGIN <名稱>`／`ORDER_COUNTEREXAMPLE_LOG_END <名稱>` 夾住印在 stdout，並保存為 e2e-runs 目錄的 `order-resume.log`、`order-transport.log`、`order-parse.log`；結果行為 `ORDER_RESUME_RESULT`、`ORDER_TRANSPORT_RESULT`、`ORDER_PARSE_RESULT`，通過時輸出 `ORDER_COUNTEREXAMPLE_PASS <名稱>`，任一項不符時以 `E2E_ORDER_*_FAILED` 及結束碼 15 中止。

接著 Runner 以 `HEALTH_ORDER_BASE_URL` 對同一個 fixture（接續反例已讓它完成 order 準備）執行 `health.sh` 的 SOAP 檢查。先確認 fixture 本身，以及不改內容的轉送代理都會通過（結束碼 0、輸出 `HEALTHY: scope=order`）；再對下列每個失敗案例各啟動一個新的轉送代理，只注入一個錯誤，fixture 資料本身不改：

| 案例 | 注入的錯誤 | 預期的 `HEALTH_FAILURES` |
|---|---|---|
| `endpoint_missing` | Endpoint 清單移除 `order` | `order_endpoint=invalid` |
| `getorder_mock_missing` | Mock 清單移除 `getOrder` | `order_mocks=invalid`（訊息含 `key=('getOrder', 'A001')`） |
| `getorderstatus_mock_missing` | Mock 清單移除 `getOrderStatus` | `order_mocks=invalid`（訊息含 `key=('getOrderStatus', 'A001')`） |
| `wsdl_operation_missing` | WSDL 中 `getOrderStatus` operation 改名 | `order_wsdl=invalid` |
| `getorder_a001_wrong` | `getOrder(A001)` 回應的 `status` 改為 `CANCELLED` | `order_get=invalid` |
| `getorderstatus_a001_wrong` | `getOrderStatus(A001)` 回應的 `status` 改為 `CANCELLED` | `order_status=invalid` |
| `b999_http_200` | B999 Fault 改回 HTTP 200 | `order_fault_status=200` |
| `b999_faultcode_notserver` | B999 的 faultcode 改為 `NotServer` | `order_fault=invalid` |

每個失敗案例都必須結束碼非 0、`HEALTH_FAILURES` 恰為預期項目、含對應的失敗訊息、沒有輸出 `HEALTHY`，而且代理確實套用了注入（否則案例不算通過）。各案例輸出以 `HEALTH_CASE_LOG_BEGIN`／`END <案例>` 夾住印在 stdout，並保存為 `health-<案例>.log`；結果行為 `HEALTH_CASE_RESULT case=<案例> exit=<結束碼>`，通過時輸出 `HEALTH_CASE_PASS <案例>`，全部通過後輸出 `HEALTH_COUNTEREXAMPLES_PASS healthy=2 failures=8`；任一項不符時以 `E2E_HEALTH_CASE_FAILED <案例>` 及結束碼 16 中止。

沙箱瀏覽器程式另把每個模式的 PNG 截圖與 WebM 錄影寫入 `nextjs-dynamic-api-manager/test-results/sandbox-main/`、`sandbox-fixtures/`、`sandbox-zero/`；先關閉 browser context，待錄影完成寫入後才關閉 browser。`qa/sandbox-e2e.sh` 不論成功或失敗都會執行結束處理：若 `AI_TEAM_E2E_ARTIFACTS` 已設定且非空，只把 `test-results` 下的 `.png`、`.webm` 依原相對子目錄複製到指定目錄；未設定、空字串或來源目錄不存在時略過。複製或清理發生錯誤不會覆蓋原本的測試結束碼，其他副檔名也不會複製。

只有所有斷言通過，才輸出 `AI_TEAM_SANDBOX_E2E_PASS <完整提交> <實際通過情境數>`。截圖不能取代斷言，亦不以本 Runner 取代既有單元測試或「移除世代檢查後應失敗」的獨立反例證據。測試固定路徑由 source-paths 限縮，不傳 Windows tools 或建置快取。

原本的過期回應反例原始差異、失敗輸出、退出碼及還原後通過紀錄保存在 `qa/evidence/`。驗收應核對 JSON 中的來源提交、建置輸入摘要、元件與輸出雜湊；若相關來源已改變，必須重做證據，不可沿用過期結果。這組本機反例只補測試辨識力，不代替沙箱驗收。
