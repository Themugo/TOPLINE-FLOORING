@echo off
setlocal EnableExtensions
REM ==================================================================================================
REM  Topline: commit and push the 2026-12-07/08 audit-and-fix update to GitHub (main).
REM  Repo: https://github.com/Themugo/TOPLINE-FLOORING
REM
REM  Run this from the project folder after copying the contents of the updated zip into it
REM  (double-click it, or run it in Command Prompt). It:
REM    1. connects the folder to the GitHub repo if it is not a git repository yet,
REM    2. removes the files this update deleted or moved (copying a zip over a folder never deletes),
REM    3. refuses to commit any .env secrets file,
REM    4. commits everything and pushes to main (rebasing on top of GitHub first, never force-pushing).
REM ==================================================================================================

set "REPO=https://github.com/Themugo/TOPLINE-FLOORING.git"
cd /d "%~dp0" || (echo Could not open the project folder. & goto :fail)
echo Project folder: %CD%

where git >nul 2>&1 || (echo Git is not installed or not on PATH. Install it from https://git-scm.com and run this again. & goto :fail)
if not exist "package.json" (echo package.json not found. Run this from the project root folder. & goto :fail)

REM ---- 1. Make sure this folder is a git repository connected to GitHub -------------------------
if not exist ".git" (
  echo This folder is not a git repository yet. Connecting it to %REPO% ...
  git init -q || goto :fail
  git remote add origin "%REPO%" || goto :fail
  git fetch origin main || (echo Could not fetch main from GitHub. Check your internet connection and GitHub sign-in. & goto :fail)
  git checkout -q -B main || goto :fail
  REM Point main at GitHub's history but keep every file in this folder as it is.
  git reset -q origin/main || goto :fail
) else (
  git remote get-url origin >nul 2>&1 || git remote add origin "%REPO%"
)
for /f "delims=" %%r in ('git remote get-url origin') do set "ORIGIN=%%r"
echo Remote origin: %ORIGIN%

for /f "delims=" %%b in ('git rev-parse --abbrev-ref HEAD') do set "BRANCH=%%b"
if /i not "%BRANCH%"=="main" (
  echo You are on branch "%BRANCH%", not main. Switch with:  git checkout main   then run this again.
  goto :fail
)

REM ---- 2. Remove files deleted or moved by this update ------------------------------------------
echo Removing files this update deleted or moved...
for %%f in (
  "public\images\topline_4.png"
  "public\images\topline_5.png"
  "public\images\services\topline_1.png"
  "public\images\services\topline_2.png"
  "public\images\services\Topline_3.png"
  "src\components\admin\MoveToStorageButton.tsx"
  "supabase\tests\g08_role_isolation_live.sql"
  "supabase\tests\g11_finance_ledger_live.sql"
  "supabase\tests\local\run-local.sh"
  "supabase\tests\local\supabase-stub.sql"
) do (
  git rm -q --cached --ignore-unmatch -- %%f >nul 2>&1
  if exist %%f del /f /q %%f
)
if exist "supabase\tests\local" rmdir /s /q "supabase\tests\local"
REM Remove the services image folder only if it is now empty (rmdir without /s never deletes files).
if exist "public\images\services" rmdir "public\images\services" 2>nul

REM ---- 3. Stage everything and make sure no secrets are included ---------------------------------
git add -A || goto :fail
git diff --cached --name-only > "%TEMP%\topline_staged.txt"
findstr /r /i "^\.env$ ^\.env\.[^/]* /\.env$ /\.env\.[^/]*" "%TEMP%\topline_staged.txt" | findstr /v /i "\.env\.example" >nul
if not errorlevel 1 (
  echo STOP: a .env secrets file is staged. Nothing was committed. Staged secret files:
  findstr /r /i "^\.env$ ^\.env\.[^/]* /\.env$ /\.env\.[^/]*" "%TEMP%\topline_staged.txt" | findstr /v /i "\.env\.example"
  git reset -q
  goto :fail
)

REM ---- 4. Commit --------------------------------------------------------------------------------
git diff --cached --quiet
if errorlevel 1 (
  > "%TEMP%\topline_commit_msg.txt" (
    echo Full audit and fixes; live DB caught up to 179 migrations; new business email
    echo.
    echo - Inbound replies: Brevo sender read from From.Address ^(was "[object Object]"^), HTML-only
    echo   emails kept; ambiguous senders go to staff review; threading, alerts and size bounds restored
    echo - WhatsApp/Brevo Conversations: messages without a provider ID skipped, not retried forever
    echo - Security: browser roles lose TRUNCATE/TRIGGER/REFERENCES incl. default privileges
    echo - Signup portal linking no longer depends on auth.users trigger order ^(no auth DDL^)
    echo - Business email is now toplinefloorandwaterproofing@gmail.com ^(code, security.txt, CMS data^)
    echo - Removed 5 corrupted photos; stock Unsplash fallbacks replaced by branded placeholders
    echo - Valid Open Graph image and static share tags; SEO preview and brand fallbacks fixed
    echo - CI: browser certification script fixed; edge function Deno type check added
    echo - Vendor chunk split; DOMPurify advisory fixed; dev server bound to localhost
    echo - SQL tests updated and moved; live-apply scripts saved in supabase/live-apply
    echo.
    echo Co-Authored-By: Claude Opus 5.5 ^<noreply@anthropic.com^>
  )
  git commit -q -F "%TEMP%\topline_commit_msg.txt" || goto :fail
  echo Committed.
) else (
  echo Nothing new to commit; pushing any existing local commits.
)

REM ---- 5. Bring in anything new on GitHub, then push --------------------------------------------
git pull --rebase origin main
if errorlevel 1 (
  echo.
  echo GitHub has changes that conflict with this update. Nothing was pushed.
  echo Resolve the conflicted files, then run:  git add -A  ^&^&  git rebase --continue  ^&^&  git push origin main
  echo Or cancel the rebase with:              git rebase --abort
  goto :fail
)
git push -u origin main || (echo Push failed. Check your GitHub sign-in ^(Git Credential Manager^) and access to the repo. & goto :fail)

echo.
echo Done. Latest commit on main:
git log -1 --oneline
echo Vercel will now rebuild the site from main.
del "%TEMP%\topline_staged.txt" "%TEMP%\topline_commit_msg.txt" >nul 2>&1
pause
exit /b 0

:fail
echo.
echo Stopped. See the message above.
pause
exit /b 1
