#!/usr/bin/env bash
# 收件箱：列出现在轮到某个角色处理的 PR 和 issue。规则见 AGENTS.md 第 4、7 节。
#
# 用法：Tools/inbox.sh G | A | Claude | 负责人
#
# 依据：
# - 标签决定“轮到谁”：待G审阅、待Claude审阅、需修改、可合并、待Claude、待负责人
# - PR 标题前缀决定作者：[G-xx] G 老师、[A-xx] A 老师、[C] Claude

set -euo pipefail

ROLE="${1:-}"
case "$ROLE" in
    G | A | Claude | 负责人) ;;
    *)
        echo "用法：Tools/inbox.sh G | A | Claude | 负责人" >&2
        exit 1
        ;;
esac

cd "$(dirname "$0")/.."
TOTAL=0

# section <标题> <处理方式> <pr|issue> <标签> <jq 过滤条件>
section() {
    local title="$1" how="$2" kind="$3" label="$4" filter="$5"
    local items
    items=$(gh "$kind" list --state open --label "$label" --limit 100 \
        --json number,title,url \
        --jq ".[] | select($filter) | \"  #\(.number) \(.title)\n      \(.url)\"")
    [[ -z "$items" ]] && return 0
    local count
    count=$(grep -c '^  #' <<<"$items")
    TOTAL=$((TOTAL + count))
    echo "■ $title（$count）"
    echo "  处理：$how"
    echo "$items"
    echo
}

mine() { printf '(.title | startswith("[%s"))' "$1"; }

echo "========== $ROLE 的收件箱 =========="
echo

case "$ROLE" in
    G)
        section "待你审阅：别人的 PR" "按 AGENTS.md 第 4 节审阅，写结论后按第 7 节改标签" \
            pr "待G审阅" "($(mine G-) | not)"
        section "待你审阅：你自己的 PR" "必须新开一个会话来审，不能在写代码的会话里审" \
            pr "待G审阅" "$(mine G-)"
        section "你的 PR 需要修改" "逐条回复并修改，推送后按第 7 节重新请求审阅" \
            pr "需修改" "$(mine G-)"
        ;;
    A)
        section "你的 PR 需要修改" "逐条回复并修改，推送后按第 7 节重新请求审阅" \
            pr "需修改" "$(mine A-)"
        ;;
    Claude)
        section "可合并" "核对所需结论都针对最新提交、CI 全绿；在授权范围内直接合并，否则改标“待负责人”" \
            pr "可合并" "true"
        section "待你加审" "审契约、架构、规则、CI、依赖相关的改动" \
            pr "待Claude审阅" "true"
        section "你的 PR 需要修改" "逐条回复并修改，推送后重新请求审阅" \
            pr "需修改" "$(mine C])"
        section "找你的 PR" "按 PR 里的说明处理" pr "待Claude" "true"
        section "找你的 issue" "契约变更、构建问题、技术验证报告等" issue "待Claude" "true"
        ;;
    负责人)
        section "需要你拍板的 PR" "看 PR 里最新一条评论说明要决定什么" pr "待负责人" "true"
        section "需要你拍板的 issue" "看 issue 里最新一条评论说明要决定什么" issue "待负责人" "true"
        ;;
esac

if [[ $TOTAL -eq 0 ]]; then
    echo "收件箱是空的，可以继续手上的任务。"
else
    echo "共 $TOTAL 项。处理完后，按 AGENTS.md 第 7 节改标签并汇报“下一位”。"
fi
