# Byte-for-byte readback for the RPi5 Linux SWD path (#1662).
# OpenOCD's verify_image needs checksum_memory, which the bcm2712 AArch64
# target lacks, so dump the region and compare it with the file instead.
# CPU0 stays halted on the stub while this runs.

proc require_same_bytes {expected actual} {
    set size [file size $expected]
    if {[file size $actual] != $size} {
        error "readback of $expected has [file size $actual] bytes, expected $size"
    }
    set e [open $expected rb]
    set a [open $actual rb]
    set offset 0
    while {$offset < $size} {
        set want [read $e 65536]
        set got [read $a 65536]
        if {[string bytelength $want] == 0} {
            break
        }
        if {$want ne $got} {
            close $e
            close $a
            set last [expr {$offset + [string bytelength $want] - 1}]
            error "readback of $expected differs within bytes $offset..$last"
        }
        incr offset [string bytelength $want]
    }
    close $e
    close $a
    if {$offset != $size} {
        error "readback of $expected stopped at byte $offset of $size"
    }
}

proc readback_verify {file address} {
    set size [file size $file]
    if {$size <= 0} {
        error "refusing to verify empty $file"
    }
    set copy "$file.readback"
    file delete $copy
    dump_image $copy $address $size
    require_same_bytes $file $copy
    file delete $copy
    echo "rpi5-linux: readback of $file matches $size bytes at [format 0x%x $address]"
}
