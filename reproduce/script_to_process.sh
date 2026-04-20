#!/bin/bash
if [ -z "$1" ];
then
    echo "Usage: $0 <page_owner_txt_file>"
    exit 1
fi
# https://www.kernel.org/doc/html/v4.18/vm/page_owner.html
# git://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git
# cd tools/mm/
# make page_owner_sort
# ln -s /root/linux/tools/mm/page_owner_sort /usr/local/bin/page_owner_sort
# cat /sys/kernel/debug/page_owner > page_owner_full.txt
# grep -v ^PFN page_owner_full.txt > page_owner.txt
# page_owner_sort page_owner.txt sorted_page_owner.txt

INPUT_FILE=$1
PAGE_SIZE_KB=4
SPECIAL_PATTERN="\\[ice\\]"

printf "%-30s %-20s %-20s %-25s %s\n" "ProcessName" "ProcessID" "PageCount" "MemoryInUse (GiB)" "Special-Count"
printf -- '-%.0s' {1..130}\n

awk -v PAGE_SIZE_KB="$PAGE_SIZE_KB" -v PATT="$SPECIAL_PATTERN" '
BEGIN {
    # 将记录分隔符设置为空行或以 "Page allocated via" 开头的行
    # 这样可以更准确地分割每一个日志块
    RS = "\n\n|Page allocated via "
}
{
    # 在处理每个新记录前，重置变量
    pname = "<unknown>"
    pid = "-1"
    pages = 0

    # 将当前记录块分割成多行，存入 lines 数组
    n = split($0, lines, "\n")

    # 遍历当前记录块的每一行来寻找所需信息
    for (i = 1; i <= n; i++) {
        # 查找并提取页数 (例如 "406151 pages")
        if (match(lines[i], /([0-9]+) pages/, page_info)) {
            pages = page_info[1]
        }
        # 查找并提取进程名和PID (例如 "pid 22207, ... (bstore_kv_sync)")
        if (match(lines[i], /pid ([0-9]+),.* \(([^)]+)\)/, p_info)) {
            pid = p_info[1]
            pname = p_info[2]
        }
    }

    # 只有当我们成功提取到有效的进程信息时，才进行统计
    if (pid != "-1") {
        key = pname SUBSEP pid
        page_counts[key] += pages

        # 累加包含特殊模式的行数
        for (i = 1; i <= n; i++) {
            if (match(lines[i], PATT)) {
                 special_counts[key]++
            }
        }
    }
}
END {
    for (key in page_counts) {
        split(key, parts, SUBSEP)
        pname = parts[1]
        pid = parts[2]

        total_pages = page_counts[key]
        total_special_calls = special_counts[key] ? special_counts[key] : 0

        mem_in_gib = (total_pages * PAGE_SIZE_KB) / (1024 * 1024)

        printf "%-30s %-20s %-20s %-25.6f %s\n", pname, pid, total_pages, mem_in_gib, total_special_calls
    }
}
' "$INPUT_FILE" | sort -k4 -nr
