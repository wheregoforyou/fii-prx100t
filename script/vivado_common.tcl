# =============================================================================
# vivado_common.tcl —— 示例工程通用构建函数
#
# 在 examples/<xx>/build.tcl 里这样用：
#     set EXAMPLE_DIR [file normalize [file dirname [info script]]]
#     set REPO_ROOT   [file normalize [file join $EXAMPLE_DIR .. ..]]
#     source [file join $REPO_ROOT script vivado_common.tcl]
#     fii_build -name xxx -top top -example $EXAMPLE_DIR \
#               -sources [list ...] -constraints [list ...]
#
# 设计原则：
#   · 不提交 .xpr —— 每次构建都从 Tcl 重新生成工程，任何机器可复现
#   · 产物统一落在 <example>/build/（已 gitignore）
# =============================================================================

proc fii_build {args} {
    array set o {
        -name        demo
        -part        xc7a100tfgg676-2
        -top         top
        -example     .
        -sources     {}
        -constraints {}
        -jobs        4
    }
    array set o $args

    foreach k {-name -top -example} {
        if {$o($k) eq ""} { error "fii_build: 缺少参数 $k" }
    }
    if {[llength $o(-sources)] == 0} { error "fii_build: -sources 为空" }

    set build_dir [file normalize [file join $o(-example) build]]
    set proj_dir  [file join $build_dir $o(-name)]
    file mkdir $build_dir

    puts ">>> 构建 $o(-name)"
    puts ">>>   part : $o(-part)"
    puts ">>>   top  : $o(-top)"
    puts ">>>   工程 : $proj_dir"

    # 每次干净重建，避免残留工程文件导致的差异
    if {[file exists $proj_dir]} { file delete -force $proj_dir }
    create_project $o(-name) $proj_dir -part $o(-part) -force

    add_files -norecurse $o(-sources)
    if {[llength $o(-constraints)] > 0} {
        add_files -fileset constrs_1 -norecurse $o(-constraints)
    }
    set_property top $o(-top) [current_fileset]
    update_compile_order -fileset sources_1

    puts ">>> 综合 ..."
    catch { reset_run synth_1 }
    launch_runs synth_1 -jobs $o(-jobs)
    wait_on_run synth_1
    if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
        error "综合失败，见 $proj_dir/$o(-name).runs/synth_1/runme.log"
    }

    puts ">>> 实现 + 生成比特流 ..."
    launch_runs impl_1 -to_step write_bitstream -jobs $o(-jobs)
    wait_on_run impl_1
    if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
        error "实现失败，见 $proj_dir/$o(-name).runs/impl_1/runme.log"
    }

    set bit [file join $proj_dir "$o(-name).runs" impl_1 "$o(-top).bit"]
    puts ""
    puts "=================================================="
    puts " 构建完成：$bit"
    puts " 烧录：Tools → Open Hardware Manager → Program Device"
    puts "=================================================="
    return $bit
}
