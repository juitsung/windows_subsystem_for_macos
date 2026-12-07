/*
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * steamwebhelper wrapper — 讓 Steam 介面在 Wine（macOS 驅動）上正常顯示
 *
 * 問題：Steam 的 steamwebhelper（Chromium 126）預設把 compositor 放在獨立的 GPU 程序，
 *       由它繪製到「瀏覽器主程序擁有的視窗」。Wine 的 macOS 驅動（winemac）不支援
 *       跨程序繪製到別人的視窗，結果 Steam 視窗全黑（2026-12-07 實測）。
 * 對策：主程序加上 Chromium 參數 --in-process-gpu，compositor 留在擁有視窗的程序裡。
 *
 * 安裝方式（scripts/install-steam.sh --wrapper）：
 *   Steam/bin/cef/cef.win64/steamwebhelper.exe       ← 本程式
 *   Steam/bin/cef/cef.win64/steamwebhelper_real.exe  ← Steam 原本的 helper
 *
 * 行為：
 *   - 找出同目錄的 steamwebhelper_real.exe，原樣轉交命令列參數。
 *   - 只有「主程序」（命令列沒有 --type=）才加 --in-process-gpu；子程序原樣轉交
 *     （Chromium 子程序通常由 real helper 以自身路徑啟動，不會經過本程式，這只是保險）。
 *   - 以 job object（KILL_ON_JOB_CLOSE）綁定子程序：本程式結束時 real helper 一併結束，
 *     避免 Steam 以為 helper 已結束、實際上卻留下孤兒程序。
 *   - 回傳 real helper 的 exit code，讓 Steam 的崩潰／重啟判斷維持正常。
 *
 * 編譯：winegcc -b x86_64-windows -mwindows -municode（見 scripts/install-steam.sh）
 */
#define WIN32_LEAN_AND_MEAN
#define UNICODE
#define _UNICODE
#include <windows.h>
#include <wchar.h>

#define REAL_NAME   L"steamwebhelper_real.exe"
#define EXTRA_FLAGS L"--in-process-gpu"

/* 跳過命令列中的 argv[0]（可能帶引號），回傳其後參數的起點 */
static const WCHAR *skip_argv0(const WCHAR *cmd)
{
    if (*cmd == L'"') {
        cmd++;
        while (*cmd && *cmd != L'"') cmd++;
        if (*cmd == L'"') cmd++;
    } else {
        while (*cmd && *cmd != L' ' && *cmd != L'\t') cmd++;
    }
    while (*cmd == L' ' || *cmd == L'\t') cmd++;
    return cmd;
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, LPWSTR unused, int show)
{
    WCHAR real[MAX_PATH], *slash, *cmdline;
    const WCHAR *args, *extra;
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION lim;
    HANDLE job;
    DWORD code = 1, len;
    size_t cap;

    (void)inst; (void)prev; (void)unused; (void)show;

    /* 1. real helper 路徑 = 本程式所在目錄 + REAL_NAME */
    len = GetModuleFileNameW(NULL, real, MAX_PATH);
    if (len == 0 || len >= MAX_PATH) return 1;
    slash = wcsrchr(real, L'\\');
    if (!slash || (size_t)(slash - real) + 1 + wcslen(REAL_NAME) >= MAX_PATH) return 1;
    wcscpy(slash + 1, REAL_NAME);

    /* 2. 組命令列："<real>" [--in-process-gpu] <原參數> */
    args = skip_argv0(GetCommandLineW());
    extra = wcsstr(args, L"--type=") ? L"" : EXTRA_FLAGS;
    cap = wcslen(real) + wcslen(extra) + wcslen(args) + 8;
    cmdline = HeapAlloc(GetProcessHeap(), 0, cap * sizeof(WCHAR));
    if (!cmdline) return 1;
    _snwprintf(cmdline, cap, L"\"%ls\"%ls%ls%ls%ls", real,
               *extra ? L" " : L"", extra, *args ? L" " : L"", args);
    cmdline[cap - 1] = 0;

    /* 3. job object：本程式結束時連帶結束 real helper */
    job = CreateJobObjectW(NULL, NULL);
    if (job) {
        ZeroMemory(&lim, sizeof(lim));
        lim.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(job, JobObjectExtendedLimitInformation, &lim, sizeof(lim));
    }

    /* 4. 啟動並等待（繼承 handle：Steam 透過繼承的管線／共享記憶體與 helper 溝通） */
    ZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si);
    if (!CreateProcessW(real, cmdline, NULL, NULL, TRUE, CREATE_SUSPENDED, NULL, NULL, &si, &pi)) {
        HeapFree(GetProcessHeap(), 0, cmdline);
        return 1;
    }
    if (job) AssignProcessToJobObject(job, pi.hProcess);
    ResumeThread(pi.hThread);
    WaitForSingleObject(pi.hProcess, INFINITE);
    GetExitCodeProcess(pi.hProcess, &code);

    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    if (job) CloseHandle(job);
    HeapFree(GetProcessHeap(), 0, cmdline);
    return (int)code;
}
