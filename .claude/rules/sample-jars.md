---
paths:
  - "endpoints/**"
  - "restfuls/**"
---

# 自訂 JAR 範例專案

這些專案是使用者撰寫 JAR 的範本，文件（`docs-site/docs/guide/quick-start.md`、`docs-site/docs/jar-dev/`）直接引用其中的類別名稱、路徑與程式碼。修改時要同步更新文件。

- `endpoints/company-endpoint`：SOAP Endpoint 範例。
- `endpoints/order-endpoint`：Gradle Kotlin DSL SOAP Endpoint 範例；示範在查無 Mock 回應時回傳 SOAP Fault。
- `restfuls/company-restful`：Gradle Kotlin DSL RESTful 範例。
- `restfuls/example-restful`：Maven RESTful 範例。
- `restfuls/inventory-restful`：Gradle Kotlin DSL RESTful 範例；示範在查無 Mock 回應時安全回傳 HTTP 404。
- `restfuls/mitake-restful`：Gradle Kotlin DSL RESTful 範例；模擬三竹簡訊 API，以 Publish URI `b2c` 回傳 UTF-8 純文字格式。

## 必須遵守

- RESTful Controller 繼承 `com.dynamicapi.jarbase.RestfulBase`，標註 `@RestController`，類別 `@RequestMapping` 第一段 = 建立時填的 Publish URI（`company-restful` 為 `/company` ↔ `company`）。
- SOAP 實作類別繼承 `com.dynamicapi.jarbase.WebserviceBase`；建立 Endpoint 時 Class 路徑填**實作類別**，不是介面。
- `findByPrimaryKey` 的第一個參數（publishUri）與管理介面建立時的 Publish URI 一致；`method` 字串與文件中的範例一致（`getResponseData`、`getCompany`、`getOrder`、`getOrderStatus`、`SmSend`、`SmBulkSend`、`SmQuery`、`SmQueryBalance`、`SmCancel`）。
- 不使用 `com.dynamicapi` 套件名稱（會被後端同名類別遮蔽）。
- 只能使用後端 classpath 上已有的套件（Spring Boot 3.2.5、CXF 4、Jackson、zipe starters 等），或把額外套件攤平打包進 JAR。
- `base.jar` 放在 `src/main/lib/base.jar`，以 `implementation(files(...))` 引用；更新方式見 `.claude/rules/base-jar.md`。
- 在 `endpoints/` 或 `restfuls/` 新增 RESTful 或 SOAP 服務時，必須在既有的 `postman/Endpoints.postman_collection.json` 中為該服務新增以服務命名的資料夾：RESTful 收錄每個 API 的呼叫請求；SOAP 收錄 WSDL 的 GET 請求與每個 operation 的 POST 請求。不得刪除、改名或覆寫既有項目，且集合必須維持有效的 Postman Collection v2.1 JSON；請求內容與驗證、交付細節依 `.agents/skills/dynamic-api-jar-builder/SKILL.md` 的工作流程第 5～7 步辦理。

## 依正式 API 文件製作時：先求簡單、符合規格

本平台只模擬 API，目的是讓呼叫端能依規格串接並拿到預期回應。收到正式 API 文件（OpenAPI、WSDL、PDF 等）時，第一版以最簡單的方式完成。

**必須符合規格**（呼叫端看得到的契約）：

- 路徑、HTTP 方法／SOAP operation、namespace、內容型別。
- 請求與回應的欄位名稱、型別、巢狀結構，以及文件定義的狀態碼與錯誤格式。

**預設不實作**（即使文件有詳細描述）：

- 資安：Token／API Key 驗證、簽章驗證、加解密、mTLS、IP 白名單、權限控管、稽核與遮罩。
- 效能與可用性：快取、限流、逾時、重試、熔斷、非同步、連線池、SLA。
- 真實商業邏輯：資料庫存取、呼叫外部系統、狀態流轉；不同情境以 `condition` 對應不同的 Mock 回應。

**處理方式**：

- 資安相關的 header 或欄位（例如 `Authorization`、`signature`）若屬於契約，可以宣告接收，但不驗證內容，也不因缺少而拒絕請求；回應中的這類欄位由 Mock 內容提供固定值。
- 驗證失敗、限流等錯誤情境需要測試時，用 Mock 回應模擬，不寫真正的檢查。
- 不為此增加額外套件、抽象層或設定。
- 略過的項目在交付摘要與範例 README 簡短列出；使用者明確要求時才實作。
- 整個請求或回應本文加密等情況，略過會改變契約，先向使用者確認。

## 建置

- Gradle toolchain 鎖定 **JDK 17**（`languageVersion = 17`），機器上需要有 JDK 17。
- 使用 `.\gradlew.bat jar`，上傳 `build/libs/*-plain.jar`。`build` 會觸發 `bootJar`，產出的 fat JAR 類別位於 `BOOT-INF/classes/`，系統無法載入，而且範例沒有 `main` 類別。
- `endpoints/order-endpoint`、`restfuls/inventory-restful` 與 `restfuls/mitake-restful` 不附 Gradle Wrapper，使用系統安裝的 Gradle 執行 `gradle jar`，同樣上傳 `build/libs/*-plain.jar`。
- `restfuls/example-restful` 使用 Maven（`pom.xml`），其他使用 Gradle Kotlin DSL。

## 範例程式的已知缺點（作為範本時注意）

`restfuls/company-restful`、`restfuls/example-restful`、`restfuls/inventory-restful` 與 `restfuls/mitake-restful` 都會在反序列化前同時判斷 Mock 回應是否為 `null` 或空白，查無時安全回傳 HTTP 404。company 與 example 範例的錯誤資料包含 `error=MOCK_RESPONSE_NOT_FOUND`、`publishUri`、`method` 與實際使用的 `condition`；命中時仍維持原本的成功回應格式 `{code:200,message:"OK",data:{...}}`。`endpoints/order-endpoint` 也有相同的空值與空白防護，並以 SOAP Fault 回應。

新寫的範例或修改時應採用相同防護，並參考 `docs-site/docs/jar-dev/base-jar.md` 的建議寫法。RESTful Controller 應直接回傳帶有 HTTP 404 的 `ResponseEntity`；不要拋出 `ResponseStatusException`，否則全域例外處理會把它轉成 HTTP 500。類別標註 `@ResponseResultBody` 的 Controller（如 company、example）不要以 `ResponseEntity<String>` 回傳 JSON，否則統一回應可能改變本文格式；`restfuls/inventory-restful` 刻意不加 `@ResponseResultBody`、以 `ResponseEntity<String>` 原樣回傳第三方格式，是另一種寫法，不適用這條限制。

方法回傳型別改成 `ResponseEntity` 後，`@ResponseResultBody` 不會再包裝 `ResponseEntity` 內的本文（部署實測：`ResponseEntity.ok(dto)` 會直接輸出裸 DTO）。因此成功與失敗分支的本文都要自行包成 `com.zipe.dto.Result`：成功分支寫成 `ResponseEntity.ok(Result.success(dto))`，查無分支寫成 `ResponseEntity.status(HttpStatus.NOT_FOUND).body(Result.failure(...))`；實際可用的方法以目前 `base.jar` 與 zipe 版本的編譯結果為準。
