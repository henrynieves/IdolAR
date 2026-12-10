#!/bin/zsh
# Publish ~/Documents/IdolAR to GitHub as IdolAR (private), using the GitHub account signed in on this Mac.
cd "$(dirname "$0")/.."
LOG="engine/logs/publish.log"; mkdir -p engine/logs
exec > >(tee "$LOG") 2>&1
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
echo "git user: $(git config --global user.name) <$(git config --global user.email)>"
[ -d .git ] || git init -b main
git add -A
git status --short | head -50
git commit -m "IdolAR: on-device image-to-3D Gaussian splats in AR on iPhone" || echo "(nothing new to commit)"
if command -v gh >/dev/null 2>&1; then
  gh auth status
  if git remote get-url origin >/dev/null 2>&1; then
    git push -u origin main
  else
    gh repo create IdolAR --private --source=. --remote=origin --push
  fi
else
  echo "NO_GH: the GitHub CLI isn't installed"
fi
git remote -v
echo "done"
