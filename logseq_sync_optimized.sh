#!/usr/bin/env bash

# --- 設定 ---
REPO_DIR="/Users/mac/Documents/Sync-Logseq"
LOG_DIR="$REPO_DIR/.logs"
LOG_FILE="$LOG_DIR/sync.log"
LAST_SYNC_TS="$REPO_DIR/.last_sync"
RUN_LOCK="$REPO_DIR/.sync_run.lockdir"
DEBOUNCE_FILE="$REPO_DIR/.sync_debounce_v2"
GIT_INDEX_LOCK="$REPO_DIR/.git/index.lock"

# --- 可透過 launchd plist 環境變數調整的參數 ---
PULL_INTERVAL="${LOGSEQ_PULL_INTERVAL:-15}"      # 定時輪詢間隔 (秒)
DEBOUNCE_GAP="${LOGSEQ_DEBOUNCE_GAP:-2}"        # 檔案變更去抖動間隔 (秒)
MAX_FILE_SIZE="${LOGSEQ_MAX_FILE_SIZE:-100000000}" # 忽略的大檔案閾值 (100MB)
GIT_TIMEOUT="${LOGSEQ_GIT_TIMEOUT:-30}"         # Git 操作超時時間 (秒)
MAX_LOCK_AGE="${LOGSEQ_MAX_LOCK_AGE:-300}"      # Git index.lock 最大存活時間 (秒)
QUIET_GAP="${LOGSEQ_QUIET_GAP:-15}"             # 本機改動靜置多久後才提交 (秒)，避免編輯中途被搶提交

# --- 初始化 ---
mkdir -p "$LOG_DIR"
touch "$LAST_SYNC_TS"

# --- 函數 ---
log() {
    # 自動加上時間戳並寫入日誌
    echo "$(date '+%Y-%m-%d %H:%M:%S'): $*" >> "$LOG_FILE"
}

manage_log_size() {
    # 自動修剪日誌，只保留最新的 1000 行
    local file="$1"
    local max_lines="${2:-1000}"
    if [ -f "$file" ] && [ "$(wc -l < "$file")" -gt "$max_lines" ]; then
        log "日誌已超過 $max_lines 行，進行修剪..."
        tail -n "$max_lines" "$file" > "$file.tmp" && mv "$file.tmp" "$file"
    fi
}

# 偵測目前是否有 git / git-lfs 子進程正在運作（避免誤刪正在使用的 index.lock）
git_busy() {
    pgrep -f 'git[[:space:]]+(fetch|merge|pull|push|commit|rebase|lfs|add|checkout|status|diff|rev-parse|reset)' >/dev/null 2>&1
}

# 清理卡住的 Git index.lock（先確認無 git 進程在跑，再按年齡判斷是否過期）
cleanup_git_lock() {
    if [ -f "$GIT_INDEX_LOCK" ]; then
        if git_busy; then
            log "⏳ Git 進程正在運作，index.lock 保留中，不清除"
            return 1
        fi
        local now lock_mtime lock_age
        now=$(date +%s)
        lock_mtime=$(stat -f %m "$GIT_INDEX_LOCK" 2>/dev/null || echo 0)
        lock_age=$((now - lock_mtime))

        if [ "$lock_age" -gt "$MAX_LOCK_AGE" ]; then
            log "🧹 偵測到過期的 Git index.lock (age=${lock_age}s，無 Git 進程)，自動清除"
            rm -f "$GIT_INDEX_LOCK"
            return 0
        else
            log "⏳ Git index.lock 存在但未過期 (age=${lock_age}s)，等待中..."
            return 1
        fi
    fi
    return 0
}

# 清理卡住的 rebase（防止孤兒狀態殘留）
cleanup_stale_rebase() {
    if [ -d "$REPO_DIR/.git/rebase-merge" ] || [ -d "$REPO_DIR/.git/rebase-apply" ]; then
        log "🧹 偵測到卡住的 rebase，自動 abort 並清除狀態目錄"
        git rebase --abort 2>/dev/null || true
        rm -rf "$REPO_DIR/.git/rebase-merge" "$REPO_DIR/.git/rebase-apply" 2>/dev/null || true
    fi
}

# 是否處於「尚未完成的合併」狀態（MERGE_HEAD 存在）
merge_in_progress() {
    [ -f "$REPO_DIR/.git/MERGE_HEAD" ]
}

# 智能重試機制：只把「本次指令」的輸出拿來判斷是否為 index.lock，避免被歷史日誌誤導
retry_with_cleanup() {
    local cmd="$1"
    local max_retries=3
    local retry_count=0
    local out

    while [ $retry_count -lt $max_retries ]; do
        out=$(eval "$cmd" 2>&1)
        local rc=$?
        echo "$out" >> "$LOG_FILE"
        if [ "$rc" -eq 0 ]; then
            return 0
        fi

        # 只檢查本次輸出是否為 index.lock 問題
        if echo "$out" | grep -q "index.lock"; then
            retry_count=$((retry_count + 1))
            log "⚠️ 嘗試 $retry_count/$max_retries: Git 操作遇到 index.lock..."

            if cleanup_git_lock; then
                log "🔄 已清理 index.lock，重試中..."
                sleep 2
                continue
            else
                log "⏳ index.lock 仍在使用中，等待 5 秒..."
                sleep 5
            fi
        else
            # 非 lock 相關錯誤（如本地改動擋住 merge、衝突），不重試清鎖
            log "⚠️ Git 操作失敗（非鎖定問題），不重試清鎖"
            return 1
        fi
    done

    log "❌ 重試 $max_retries 次後仍失敗"
    return 1
}

# --- 主邏輯 ---
cd "$REPO_DIR" || exit 1

# 啟動時清理：確保沒有因上次異常中斷而殘留的鎖
rmdir "$RUN_LOCK" 2>/dev/null || true
cleanup_git_lock
cleanup_stale_rebase
manage_log_size "$LOG_FILE"

# 分支自偵測 (可由 LOGSEQ_SYNC_BRANCH 環境變數覆蓋)
BRANCH="${LOGSEQ_SYNC_BRANCH:-$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null | sed 's#origin/##')}"
[ -z "$BRANCH" ] && BRANCH="main"
log "🚀 同步服務啟動。監控分支: $BRANCH"

# 函數：列出超過大小限制的檔案
list_large_files() {
    git ls-files -m -o --exclude-standard -z | while IFS= read -r -d '' f; do
        [ ! -f "$f" ] && continue
        local size
        size=$(stat -f%z "$f" 2>/dev/null || stat -c%s "$f" 2>/dev/null)
        [ "${size:-0}" -gt "$MAX_FILE_SIZE" ] && printf '%s\0' "$f"
    done
}

# 判斷單一檔案正文是否仍含衝突標記（<<<<<<< / ======= / >>>>>>>，行首可帶縮排）
# 注意：必須三種標記都查；只查首尾會漏掉中間的 =======
file_has_conflict_marker() {
    local f="$1"
    [ -f "$f" ] || return 1
    grep -qE '^[[:space:]]*(<{7}|>{7})[[:space:]]' "$f" && return 0
    grep -qE '^[[:space:]]*={7}[[:space:]]*$' "$f" && return 0
    return 1
}

# 列出正文仍帶衝突標記的檔案
# 候選來源必須涵蓋四種狀態：git 未合併(U)、工作區已修改、未追蹤、已暫存相對 HEAD 有差異
# 否則衝突檔一旦被 git add 暫存，會同時從 -m/-o 與 U 狀態消失，造成誤判「已解決」
list_conflict_marker_files() {
    local f
    {
        git diff --name-only --diff-filter=U
        git ls-files -m
        git ls-files -o --exclude-standard
        git diff --cached --name-only
    } | sort -u | while IFS= read -r f; do
        [ -z "$f" ] && continue
        if file_has_conflict_marker "$f"; then
            printf '%s\0' "$f"
        fi
    done
}

# 提交前防線：只要還有檔案帶衝突標記，就禁止自動 add / commit / 收尾
# 返回 0=乾淨可提交；1=仍有標記，本輪暫停
guard_no_conflict_markers() {
    local marked
    marked=$(list_conflict_marker_files)
    if [ -n "$marked" ]; then
        log "⛔ 檔案仍含衝突標記，本輪禁止自動暫存/提交，等待手動解決: $(printf '%s' "$marked" | tr '\0' ' ')"
        return 1
    fi
    return 0
}

# 衝突檢查：標記已被清空的文件自動暫存；仍含衝突標記則返回 1，要求暫停
# 同時參考 git 未合併狀態（diff-filter=U）與正文標記掃描，避免檔案被暫存後 U 狀態消失而誤判已解決
stage_resolved_conflicts() {
    local f remaining
    remaining=""

    # 1) git 標記為未合併（U）的檔案：標記清空才暫存，否則列入未解決
    while IFS= read -r -d '' f; do
        if file_has_conflict_marker "$f"; then
            remaining="$remaining $f"
        else
            git add -- "$f" 2>/dev/null && log "✅ 衝突標記已清除，自動暫存: $f"
        fi
    done < <(git diff --name-only --diff-filter=U -z)

    # 2) 其他任何狀態（已修改/未追蹤/已暫存）正文帶標記，同樣列為未解決（不暫存）
    while IFS= read -r -d '' f; do
        case " $remaining " in *" $f "*) ;; *) remaining="$remaining $f";; esac
    done < <(list_conflict_marker_files)

    if [ -n "$remaining" ]; then
        log "⛔ 仍有未解決衝突:${remaining}，暫停自動同步，等待手動修復"
        return 1
    fi
    log "✅ 衝突已全部解決"
    return 0
}

# merge 前：把「已靜置夠久」的本地改動先提交，避免未提交改動擋住 merge
# 仍在編輯中的檔案本輪不動，等下一輪靜置後再合併
commit_settled_changes() {
    local changed newest_mtime now quiet_age large_files

    changed=$(git ls-files -m -o --exclude-standard)
    [ -z "$changed" ] && return 0

    # 静置檢查：最新改動若仍在編輯保護期內，本輪不提交、不 merge
    newest_mtime=$(git ls-files -m -o --exclude-standard -z | xargs -0 stat -f %m 2>/dev/null | sort -n | tail -1)
    if [ -n "$newest_mtime" ]; then
        now=$(date +%s)
        quiet_age=$((now - newest_mtime))
        if [ "$quiet_age" -lt "$QUIET_GAP" ]; then
            log "⏳ 尚有檔案仍在編輯中 (${quiet_age}s < ${QUIET_GAP}s)，本輪先不提交、不合併，待靜置後下一輪處理"
            return 1
        fi
    fi

    # 提交前防線：帶衝突標記的檔案一律不暫存、不提交，避免殘留標記被固化進歷史
    if ! guard_no_conflict_markers; then
        return 1
    fi

    retry_with_cleanup "git add -A"

    # 檢查並取消暫存過大的檔案
    large_files=$(list_large_files)
    if [ -n "$large_files" ]; then
        printf '%s' "$large_files" | xargs -0 -I{} git reset -q HEAD -- "{}"
        log "⛔ 跳過超大檔案: $(printf '%s' "$large_files" | tr '\0' ' ')"
    fi

    if ! git diff --cached --quiet; then
        if retry_with_cleanup "git commit -m 'Auto-sync: $(date '+%Y-%m-%d %H:%M:%S')'"; then
            log "📝 本地已靜置變更已提交（merge 前）"
        else
            log "⚠️ 本地變更提交失敗，保留工作區不動"
            return 1
        fi
    fi
    return 0
}

# 推送兜底：只要本地已有領先提交（且工作區未帶衝突標記），就推送
# 抽成獨立函數，供正常結尾與 merge 失敗暫停前共用，避免已提交內容卡住推不上去
push_ahead_commits() {
    local ahead_commits
    ahead_commits=$(git rev-list --count "origin/$BRANCH..HEAD" 2>/dev/null || echo 0)
    if [ "$ahead_commits" -gt 0 ]; then
        retry_with_cleanup "timeout '$GIT_TIMEOUT' git lfs push origin '$BRANCH'" || log "⚠️ LFS push 失敗"
        if retry_with_cleanup "timeout '$GIT_TIMEOUT' git push origin '$BRANCH'"; then
            log "📤 已推送 $ahead_commits 個提交至遠端"
        else
            log "⚠️ 推送失敗或超時（不強制推送）"
        fi
    else
        log "ℹ️ 本地與遠端一致，無需推送"
    fi
}

# 核心同步函數
sync_repo() {
    # 使用目錄作為互斥鎖，防止多個同步任務同時執行
    if ! mkdir "$RUN_LOCK" 2>/dev/null; then
        if [ -d "$RUN_LOCK" ]; then
            local now m_ts age
            now=$(date +%s)
            m_ts=$(stat -f %m "$RUN_LOCK" 2>/dev/null || echo 0)
            age=$((now - m_ts))
            # 如果鎖已存在超過 45 秒，視為過期鎖並嘗試清除
            if [ "$age" -gt 45 ]; then
                log "🧹 偵測到過期鎖 (age=${age}s)，嘗試清除"
                rmdir "$RUN_LOCK" 2>/dev/null && mkdir "$RUN_LOCK" 2>/dev/null || { log "⏳ 清除鎖失敗，仍有同步在進行，略過本次"; return 0; }
            else
                log "⏳ 另一個同步仍在進行 (${age}s)，略過本次"
                return 0
            fi
        else
            log "⏳ 另一個同步仍在進行，略過本次"
            return 0
        fi
    fi
    # 確保函數結束時自動解鎖
    trap 'rmdir "$RUN_LOCK" 2>/dev/null || true' RETURN

    log "🎯 [核心同步] 開始..."

    # 清理可能存在的舊 lock（在任何 Git 操作前）
    cleanup_git_lock
    cleanup_stale_rebase

    # ---- 分支 A：處於未完成的合併，只做衝突收尾，不重複 checkout / fetch / merge ----
    if merge_in_progress; then
        log "⚠️ 偵測到未完成的合併（MERGE_HEAD 存在），跳過重複 checkout/merge，僅處理衝突收尾"

        if ! stage_resolved_conflicts; then
            touch "$LAST_SYNC_TS"
            return 0
        fi

        # 衝突標記已清空：先做靜置檢查，避免編輯中途搶提交
        local newest_mtime now quiet_age
        newest_mtime=$(git ls-files -m -o --exclude-standard -z | xargs -0 stat -f %m 2>/dev/null | sort -n | tail -1)
        if [ -n "$newest_mtime" ]; then
            now=$(date +%s)
            quiet_age=$((now - newest_mtime))
            if [ "$quiet_age" -lt "$QUIET_GAP" ]; then
                log "⏳ 衝突檔案仍在編輯中 (${quiet_age}s < ${QUIET_GAP}s)，靜置後下一輪收尾"
                touch "$LAST_SYNC_TS"
                return 0
            fi
        fi

        # 收尾前防線：仍帶標記就不收尾提交，保留現狀等待手動解決
        if ! guard_no_conflict_markers; then
            touch "$LAST_SYNC_TS"
            return 0
        fi

        retry_with_cleanup "git add -A"

        local large_files
        large_files=$(list_large_files)
        if [ -n "$large_files" ]; then
            printf '%s' "$large_files" | xargs -0 -I{} git reset -q HEAD -- "{}"
            log "⛔ 跳過超大檔案: $(printf '%s' "$large_files" | tr '\0' ' ')"
        fi

        if ! git diff --cached --quiet; then
            # --no-edit 收尾本次 merge，保留 merge 提交訊息
            if retry_with_cleanup "git commit --no-edit"; then
                log "📝 衝突已解決，合併提交完成"
                retry_with_cleanup "timeout '$GIT_TIMEOUT' git lfs push origin '$BRANCH'" || log "⚠️ LFS push 失敗"
                if retry_with_cleanup "timeout '$GIT_TIMEOUT' git push origin '$BRANCH'"; then
                    log "📤 成功推送至遠端"
                else
                    log "⚠️ 推送失敗或超時（不強制推送）"
                fi
            else
                log "⚠️ 合併收尾提交失敗，保留工作區不動"
                touch "$LAST_SYNC_TS"
                return 0
            fi
        else
            log "ℹ️ 衝突已解決但暫存區無內容，無需收尾提交"
        fi

        touch "$LAST_SYNC_TS"
        log "✅ [核心同步] 完成"
        return 0
    fi

    # 使用智能重試機制執行 checkout
    if ! retry_with_cleanup "git checkout '$BRANCH'"; then
        # 如果分支不存在，创建它
        cleanup_git_lock  # 再次确保没有锁
        git checkout -B "$BRANCH" >> "$LOG_FILE" 2>&1
    fi

    # Fetch with retry
    if ! retry_with_cleanup "timeout '$GIT_TIMEOUT' git fetch origin"; then
        log "⚠️ Fetch 超時或失敗"
    fi

    # 预检：若已處於衝突態，先看標記是否已被用戶清空；未解決則本輪直接暫停，不 merge、不提交
    if ! stage_resolved_conflicts; then
        touch "$LAST_SYNC_TS"
        return 0
    fi

    # merge 前：先把已靜置好的本地改動提交，避免未提交改動擋住 merge
    if ! commit_settled_changes; then
        touch "$LAST_SYNC_TS"
        return 0
    fi

    local local_head remote_head
    local_head=$(git rev-parse HEAD 2>/dev/null || echo "N/A")
    remote_head=$(timeout "$GIT_TIMEOUT" git ls-remote origin -h "refs/heads/$BRANCH" | cut -f1)

    log "🧭 本地 HEAD: ${local_head:0:12}, 遠端 HEAD: ${remote_head:0:12}"

    # 只有當遠端有更新時才執行合併（普通 merge；不 rebase、不硬重置覆蓋本地）
    if [ -n "$remote_head" ] && [ "$local_head" != "$remote_head" ]; then
        if retry_with_cleanup "timeout '$GIT_TIMEOUT' git merge --no-edit 'origin/$BRANCH'"; then
            log "📥 已合併遠端更新"
            # 合併成功後拉取 LFS 物件
            retry_with_cleanup "timeout '$GIT_TIMEOUT' git lfs pull origin '$BRANCH'" || log "⚠️ LFS pull 失敗，保留本地狀態"
        else
            # 區分「衝突」與「其他失敗」：同時看 U 狀態與正文標記，避免暫存後 U 消失誤判
            if [ -n "$(git diff --name-only --diff-filter=U)" ] || [ -n "$(list_conflict_marker_files)" ]; then
                log "⚠️ 合併發生衝突，衝突標記已保留；請在 Logseq 中逐段解決並儲存，解決前暫停自動提交"
            else
                log "⚠️ 拉取或合併失敗，保留本地工作區不動（不 reset、不強推）；本地未提交改動待靜置後下一輪重試"
            fi
            cleanup_stale_rebase
            # 兜底：把本地已有的乾淨領先提交先推上去，避免再次卡死推送
            push_ahead_commits
            touch "$LAST_SYNC_TS"
            return 0
        fi
    else
        log "✅ 本地已是最新，無需拉取"
    fi

    # merge 後再次確認衝突是否都已解決；未解決則暫停，不進入自動提交
    if ! stage_resolved_conflicts; then
        touch "$LAST_SYNC_TS"
        return 0
    fi

    # 編輯靜置檢查：改動文件若最近 QUIET_GAP 秒內仍被修改，本輪先不提交，留待下一輪
    local newest_mtime now quiet_age
    newest_mtime=$(git ls-files -m -o --exclude-standard -z | xargs -0 stat -f %m 2>/dev/null | sort -n | tail -1)
    if [ -n "$newest_mtime" ]; then
        now=$(date +%s)
        quiet_age=$((now - newest_mtime))
        if [ "$quiet_age" -lt "$QUIET_GAP" ]; then
            log "⏳ 檔案仍在編輯中 (${quiet_age}s < ${QUIET_GAP}s)，靜置後下一輪再提交"
            touch "$LAST_SYNC_TS"
            return 0
        fi
    fi

    # 提交前防線：帶標記不暫存、不提交
    if ! guard_no_conflict_markers; then
        touch "$LAST_SYNC_TS"
        return 0
    fi

    # 使用重試機制執行 add
    retry_with_cleanup "git add -A"

    # 檢查並取消暫存過大的檔案
    local large_files
    large_files=$(list_large_files)
    if [ -n "$large_files" ]; then
        printf '%s' "$large_files" | xargs -0 -I{} git reset -q HEAD -- "{}"
        log "⛔ 跳過超大檔案: $(printf '%s' "$large_files" | tr '\0' ' ')"
    fi

    # 有暫存變更時先提交
    if ! git diff --cached --quiet; then
        if retry_with_cleanup "git commit -m 'Auto-sync: $(date '+%Y-%m-%d %H:%M:%S')'"; then
            log "📝 本地變更已提交"
        else
            log "⚠️ 本地變更提交失敗，保留工作區不動"
        fi
    else
        log "ℹ️ 無待提交變更"
    fi

    # 統一推送：不論本輪是否新提交，只要本地領先遠端就推送
    push_ahead_commits

    touch "$LAST_SYNC_TS"
    log "✅ [核心同步] 完成"
}

# 檔案系統監控 (需要 fswatch)
watch_filesystem() {
    if ! command -v fswatch >/dev/null 2>&1; then
        log "⚠️ 未安裝 fswatch，將僅使用定時輪詢"
        return 0
    fi
    log "👁️ 啟動 fswatch 檔案監控..."
    fswatch -r -l 2 "$REPO_DIR" \
        --exclude="\.git/" \
        --exclude="\.logs/.*" \
        --exclude="\.sync_run\.lockdir" \
        --exclude="\.last_sync" \
        --exclude="\.sync_debounce" \
        --event Updated --event Created --event Removed \
    | while read -r event; do
        local now
        now=$(date +%s)
        echo "$now" > "$DEBOUNCE_FILE"
        (
            sleep "$DEBOUNCE_GAP"
            local last_event_ts
            last_event_ts=$(cat "$DEBOUNCE_FILE" 2>/dev/null || echo 0)
            # 透過比對時間戳實現去抖動
            if [ "${last_event_ts:-0}" -eq "$now" ]; then
                log "📁 偵測到檔案變更，觸發同步"
                sync_repo
            fi
        ) &
    done
}

# 遠端輪詢
poll_remote() {
    while true; do
        sleep "$PULL_INTERVAL"
        log "⏱️ 執行定時遠端檢查..."
        sync_repo
    done
}

# --- 啟動並行任務 ---
watch_filesystem &
poll_remote &
wait
