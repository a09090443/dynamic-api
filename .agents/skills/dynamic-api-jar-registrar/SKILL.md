---
name: dynamic-api-jar-registrar
description: 'Use when registering an already-built JAR as a NEW Dynamic API Manager RESTful service or SOAP Endpoint: upload the JAR, create the service record, enable it, optionally create and enable Mock responses, and verify the call. Not for replacing the JAR of an existing service (use dynamic-api-jar-updater) or for building the JAR (use dynamic-api-jar-builder).'
argument-hint: '[JAR 路徑、服務類型、publishUri、classPath（SOAP 另需 beanName）、管理 API base URL]'
---

# Dynamic API JAR Registrar

把已建置完成的 JAR 註冊成 Dynamic API Manager 的**新** RESTful 服務或 SOAP Endpoint：上傳 JAR → 建立服務設定 → 啟用 → （選用）建立並啟用 Mock 回應 → 呼叫驗證。此 skill 不負責開發或建置 JAR，也不更新既有服務。

## 適用情境

- 使用者已有 `-plain.jar`（例如由 `dynamic-api-jar-builder` 產出），要在系統上建立新服務並發布。
- 使用者要透過管理 API 在 CI 或批次腳本中建立服務，或需要管理介面的新增步驟。
- 使用者要在註冊後一併建立 Mock 回應，讓服務可以實際回應。

**不適用**：目標 `publishUri` 已存在的服務要換 JAR → 改用 `dynamic-api-jar-updater`；JAR 還沒建置 → 改用 `dynamic-api-jar-builder`。

## 必要輸入

| 項目 | RESTful | SOAP Endpoint |
|---|---|---|
| JAR 檔案路徑 | 必填 | 必填 |
| `publishUri` | 必填，必須等於 Controller 類別 `@RequestMapping` 第一段 | 必填，決定 `/webservice/{publishUri}` |
| `classPath` | Controller 完整類別名稱 | 實作類別完整名稱（不是 SEI 介面） |
| `beanName` | — | 必填，不可與系統內建 Bean 同名 |
| `ignoreCdata` | — | 選填，預設 `false` |
| 管理 API base URL | 必填，見下方說明 | 同左 |

- **base URL**：使用者沒有指定時，先詢問「是否註冊到本機預設的 `http://localhost:8080/dynamic-api`？」，得到確認才使用；不可在未確認的情況下自行選定主機、port 或環境。
- `publishUri`、`classPath`、`beanName` 若能從 JAR 或其 README 唯一確認，可採用並在摘要列出；有歧義就先詢問。
- 無法連線管理 API 時，改提供下方「管理介面手動方式」，不要宣稱已註冊。

## 註冊流程

先讀 `docs-site/docs/jar-dev/build-deploy.md`；欄位與錯誤格式參考 `docs-site/docs/sdd/api/conventions.md`、`restful.md`、`endpoint.md`、`common.md`。以下路徑皆相對於 base URL：RESTful 為 `/api`，SOAP 為 `/ws`，上傳與 Mock 回應為 `/common`。

1. **確認 `publishUri` 尚未被使用（必做）**
   - 呼叫 `GET /api/getControllers` 或 `GET /ws/getEndpoints`，檢查清單中沒有相同 `publishUri`。
   - **系統不會擋重複的 `publishUri`**：`saveController`／`saveWebService` 遇到既有主鍵會直接覆寫原設定（改成停用、改指新 JAR），且回應成功。若已存在，停止並請使用者決定：換一個 `publishUri`，或改用 `dynamic-api-jar-updater` 更新既有服務。
   - 也可用 `POST /common/getResponseList`（`{"publishUri":"...","serviceType":"RESTFUL"}` 或 `"ENDPOINT"`）查看該 URI 是否殘留舊 Mock 回應；刪除服務不會刪回應，同名重建時會直接沿用。發現殘留時告知使用者，不要自行刪除。

2. **檢查 JAR**
   - 檔案存在、副檔名為 `.jar`、不超過 100 MB。
   - `jar tf <jar-path>`：類別在 JAR 根目錄（不在 `BOOT-INF/classes/`），沒有包含 `com/dynamicapi/**`，且 `classPath` 對應的 `.class` 存在。
   - RESTful：確認 Controller 有 `@RestController`，且類別 `@RequestMapping` 第一段等於 `publishUri`；否則啟用會失敗（沒有 `@RestController` 時不報錯但不會註冊任何路由）。

3. **上傳 JAR**
   - `POST /common/uploadJarFile`，`multipart/form-data`，欄位名稱 `file`：

     ```bash
     curl -F "file=@build/libs/company-restful-1.0-plain.jar" "$BASE/common/uploadJarFile"
     ```

   - 確認回應 `code=200`，取出 `data.jarFileId`。系統另存為 `{UUID}.jar`，不保留原始檔名。上傳失敗（空檔或非 `.jar` 回 `code=400`）就停止。

4. **建立服務設定**
   - RESTful：`POST /api/saveController`

     ```json
     { "publishUri": "company", "classPath": "com.company.controller.CompanyController", "jarFileId": "<jarFileId>" }
     ```

   - SOAP：`POST /ws/saveWebService`

     ```json
     { "publishUri": "company", "beanName": "companyWebServiceImpl",
       "classPath": "com.company.webservice.impl.CompanyWebServiceImpl",
       "jarFileId": "<jarFileId>", "ignoreCdata": false }
     ```

   - 必填欄位空白回 HTTP 200 + `code=400`；寫入失敗時 RESTful 為 HTTP 500，SOAP 為 `code=400`。HTTP 500 的本文可能是純文字或 `{code,message,data}`，兩種都要能判讀。
   - 建立成功後服務為**停用**。若這一步失敗，回報已上傳的 `jarFileId`，不要自行刪除檔案。

5. **啟用服務**
   - `GET /api/switchController?publishUri={publishUri}&isActive=true` 或 `GET /ws/switchWebService?publishUri={publishUri}&isActive=true`。
   - 啟用失敗（類別找不到、路徑不一致、Bean 建立失敗）會回 HTTP 500。再查一次清單確認 `isActive=true`；失敗時停止，回報錯誤訊息並建議檢查 `classPath`、`@RequestMapping`、相依套件與後端日誌（`docs-site/docs/guide/troubleshooting.md`）。

6. **建立並啟用 Mock 回應（使用者有提供或要求時）**
   - `method` 與 `condition` 必須和 JAR 程式呼叫 `findByPrimaryKey` 時傳入的值**完全一致**（字串相等，包含 JSON 欄位順序、`null` 欄位與空白）。依 JAR 的 README 或原始碼確認規則，不要臆測。
   - `POST /common/saveMockResponse`：

     ```json
     { "publishUri": "company", "method": "getResponseData", "serviceType": "RESTFUL",
       "condition": "{\"name\":\"Acme\",\"address\":null}", "responseContent": "{\"name\":\"Acme\"}" }
     ```

     `serviceType` 必須帶 `RESTFUL` 或 `ENDPOINT`（API 不檢查，漏帶就永遠不會命中）。成功時 `data.id` 為回應 ID，回應建立後為停用。
   - `GET /common/switchResponse?id={id}&isActive=true`。此 API 會吞掉例外、一律回成功，所以要再用 `POST /common/getResponseList` 確認 `isActive=true`。

7. **呼叫驗證**
   - RESTful：呼叫 `{base}/{publishUri}/...` 的實際路由（網址 = base + 類別 `@RequestMapping` + 方法對應）。
   - SOAP：開啟 `{base}/webservice/{publishUri}?wsdl` 確認 WSDL，再送出 SOAP 請求。
   - 有建立 Mock 回應時，用與 `condition` 相符的請求確認拿到預期內容。只有實際執行成功才宣稱「已驗證」；沒有呼叫就明確說是「已註冊、未驗證」。

## 管理介面手動方式

無法連線管理 API 時，提供下列步驟給使用者自行操作：

1. 開啟 `{base}/restful` 或 `{base}/endpoint`，先確認清單中沒有相同的 Publish URI。
2. 按 **新增 RESTful**／**新增 Endpoint**，填入 Publish URI、Class 路徑（SOAP 另填 Bean 名稱、視需要勾 Ignore CDATA），選擇 `-plain.jar` 後儲存。
3. 打開該列的開關啟用；失敗時畫面會顯示錯誤，開關維持關閉。
4. 按該列的 **回應清單** 新增 Mock 回應，再逐筆打開開關。
5. 呼叫服務網址或開啟 WSDL 驗證。

## 安全與操作限制

- 系統沒有認證機制；註冊前確認 base URL 是使用者指定的環境。
- 只建立使用者指定的服務；不刪除、不覆寫、不批次變更其他服務，也不修改既有 Mock 回應。
- 最終摘要列出：服務類型、`publishUri`、`classPath`（與 `beanName`）、JAR 原始路徑與系統檔名、`jarFileId`、啟用結果、建立的 Mock 回應 ID 與狀態、實際驗證結果，以及任何未完成的步驟。
