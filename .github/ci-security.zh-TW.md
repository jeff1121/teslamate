# CI 品質與安全檢查

這些工作流程在 PR 更新和推送到 `main` 時提供品質檢查、漏洞掃描及軟體物料清單（SBOM）。程式碼品質沿用 `DevOps` 的檢查結果，不使用 GitHub Code Quality 或 Copilot 自動評論。

| 檢查                                     | 檢查內容                                                                                                  | 結果位置與失敗條件                                                                                                                        |
| ---------------------------------------- | --------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- |
| [程式碼品質](workflows/devops.yml)       | 現有的格式化、拼字、授權、Actions 安全檢查，以及適用的 Elixir、Rust、Nix 靜態檢查與測試。                 | PR 或 Actions 的 `DevOps result`；沿用既有合併門檻。                                                                                      |
| [CodeQL](workflows/codeql.yml)           | 不建置專案，分別分析 GitHub Actions、JavaScript／TypeScript、Rust 的原始碼。                              | **安全性與品質 → 程式碼掃描**（Code Scanning）。發現問題不會單獨使分析工作失敗；合併規則不變。                                            |
| [OSV-Scanner](workflows/osv-scanner.yml) | PR 比對基準與合併版本；`main` 推送、排程、手動與合併佇列跑全量掃描。                                      | PR 新增漏洞會使掃描失敗；全量掃描只回報漏洞。結果見 Code Scanning 和執行紀錄的成果檔；合併佇列只保留成果檔。                              |
| [Trivy](workflows/trivy.yml)             | 掃描來源依賴、支援的 npm 開發相依與 Dockerfile 設定，並建置、掃描 TeslaMate 和 Grafana 成品。不掃描秘密。 | JSON 成果檔為 `trivy-results`（來源）、`trivy-teslamate-image`、`trivy-grafana-image`。發現漏洞只回報；建置、掃描或上傳失敗仍使工作失敗。 |
| [Syft](workflows/syft-sbom.yml)          | 以原始碼產生 SPDX JSON SBOM。                                                                             | 在該次執行的成果檔下載 `source-sbom-spdx`。不附加到 GitHub Release、不寫入依賴圖，也不取代既有的容器映像 SBOM。                           |

## 觸發與權限

- 自動檢查的 PR 目標分支是 `main`。CodeQL、Trivy、Syft 也檢查只改 `.github` 的 PR 及對應的 `main` 推送；DevOps 與 OSV 則保留原有的 `.github` 路徑過濾。若變更同時包含 `.github` 和其他目錄，既有路徑判斷仍可能略過相關工作。維護者審查工作流程後，可在有權限的分支上手動執行原流程（`workflow_dispatch`）；手動結果不取代 PR 的必要檢查。
- 三項新流程使用 `pull_request`，不使用 `pull_request_target`，也不提供 PAT 或專案秘密。Trivy、Syft 只需要讀取內容；只有上傳 Code Scanning 的工作宣告 `security-events: write`。外部 fork PR 仍受 GitHub 的執行核准與權限限制。
- CodeQL 使用 [GitHub Code Scanning 的進階設定](https://docs.github.com/en/code-security/how-tos/find-and-fix-code-vulnerabilities/configure-code-scanning/configuring-advanced-setup-for-code-scanning)。須啟用 GitHub Actions，且儲存庫須為公開或已具備 GitHub Code Security；同一儲存庫不能同時使用 CodeQL 的預設設定與這個進階流程。若上傳被儲存庫設定拒絕，由管理員確認設定，不另加權杖來提高 fork PR 的權限。

## 涵蓋範圍

- 原始碼依賴掃描可讀取 `elixir/mix.lock`、`rust/Cargo.lock`、`elixir/assets/package-lock.json` 和 `website/package-lock.json`。各工具的套件辨識與漏洞資料不同，npm `file:` 本機連結不等同於已掃描的 npm 套件。
- CodeQL 不支援 Elixir；Elixir 原始碼仍由現有 DevOps 流程檢查，Hex 依賴則由鎖定檔掃描涵蓋。
- 原始碼掃描不涵蓋 `flake.lock` 的 Nix 依賴。Trivy 成品掃描涵蓋 CI 建置的兩個最終映像（含可辨識的 Grafana 官方底層套件），不掃 PostgreSQL、Mosquitto 等其他服務映像，也未編譯或分析 Grafana 官方的介面原始碼。
- CI 完成不代表零漏洞，也不保證日後或不同平台建出的映像相同。部署時須核對實際使用的 `main` 提交；[繁中 Compose 指南](../DOCKER-COMPOSE.zh-TW.md)說明怎麼核對與啟動。

更新外部 Actions 時，請核對官方發行版對應的完整提交 SHA，並保留版本註解。儲存庫內引用保留 [GitHub.com 的 `$/` 語法](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#jobsjob_iduses)，使工作流程和被引用的內容使用相同提交。`actionlint` v1.7.12 尚不辨識 `$/`；驗證原始工作流程時，請使用支援此語法的工具，例如 `zizmor`。
