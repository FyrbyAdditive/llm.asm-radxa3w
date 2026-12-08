// npu-list.inc -- the register list of an NPU matmul task (npu.s): 113 entries and the tail.
// Data traced from Rockchip's librknnrt 2.3.0 (tests/logs/2026-12-07-linux-npu.log).
        .quad   0x02010000000e1004
        .quad   0x04010000000e2004
        .quad   0x08010000000e3004
        .quad   0x0201000000001040             // set for the shape
        .quad   0x10010000000e4004
        .quad   0x020100000000100c
        .quad   0x0201000000001010             // set for the shape
        .quad   0x0201000000091014
        .quad   0x0201000000001018
        .quad   0x0201000000001020             // set for the shape
        .quad   0x0201000000001024             // set for the shape
        .quad   0x0201000000011028
        .quad   0x020100000000102c             // set for the shape
        .quad   0x0201000000001030             // set for the shape
        .quad   0x0201000000001034             // set for the shape
        .quad   0x0201000000001038             // set for the shape
        .quad   0x0201000000001040             // set for the shape
        .quad   0x0201000000001044             // set for the shape
        .quad   0x02010000000a104c
        .quad   0x0201000100001050
        .quad   0x0201000100001054
        .quad   0x0201000100001058
        .quad   0x020100010000105c
        .quad   0x0201000000001060
        .quad   0x0201000000001064
        .quad   0x0201000000001068
        .quad   0x0201000000001070             // set for the shape
        .quad   0x0201000000001074
        .quad   0x020100171c071078
        .quad   0x020100000000107c             // set for the shape
        .quad   0x0201000000011080
        .quad   0x0201000000001084             // set for the shape
        .quad   0x0201000000001088             // set for the shape
        .quad   0x0201000000001100
        .quad   0x0201000000001104
        .quad   0x0201000000001110             // set for the shape
        .quad   0x0201000000001114
        .quad   0x0201000000001118
        .quad   0x020100000000111c
        .quad   0x0201000000001120
        .quad   0x0201000000001124
        .quad   0x0201000000001128
        .quad   0x020100000000112c
        .quad   0x0201000000001130
        .quad   0x0201000000001134
        .quad   0x0201000000001138
        .quad   0x020100000000113c
        .quad   0x0201000000001140
        .quad   0x0201000000001144
        .quad   0x0201000000001148
        .quad   0x020100000000114c
        .quad   0x0201000000001210
        .quad   0x0201000000001214
        .quad   0x0201000000001218
        .quad   0x020100000000121c
        .quad   0x0201000000001220
        .quad   0x0201000000001224
        .quad   0x0201000000001228
        .quad   0x020100000000122c
        .quad   0x0201000000001230
        .quad   0x040100000001200c
        .quad   0x080100000000300c
        .quad   0x0801000000003010             // set for the shape
        .quad   0x0801000000003014             // set for the shape
        .quad   0x080100000000302c
        .quad   0x100100000108400c
        .quad   0x1001800000004010
        .quad   0x1001000000004014
        .quad   0x1001000000004020             // set for the shape
        .quad   0x1001000000104024
        .quad   0x1001000000004030
        .quad   0x1001000000004034             // set for the shape
        .quad   0x1001000000004038             // set for the shape
        .quad   0x100100000000403c             // set for the shape
        .quad   0x1001000000534040
        .quad   0x1001000000004044
        .quad   0x1001000000004048
        .quad   0x100100000000404c
        .quad   0x10010000036c4050
        .quad   0x1001000000004054
        .quad   0x1001000000534060
        .quad   0x1001000000004064
        .quad   0x1001000000004068
        .quad   0x100100000000406c
        .quad   0x1001000003834070
        .quad   0x1001000000004074
        .quad   0x1001000000014078
        .quad   0x100100000000407c
        .quad   0x1001000000004080
        .quad   0x1001000000014084
        .quad   0x1001000000004088
        .quad   0x1001000000004090
        .quad   0x1001000000004094
        .quad   0x1001000000004098
        .quad   0x100100000000409c
        .quad   0x10010000000040a0
        .quad   0x10010000000040a4
        .quad   0x10010000000040a8
        .quad   0x10010000000040ac
        .quad   0x10010000004040c0
        .quad   0x10010000000040c4
        .quad   0x1001000000004100
        .quad   0x1001000000004104
        .quad   0x1001000000004108
        .quad   0x100100000000410c
        .quad   0x1001000000004110
        .quad   0x1001000000004114
        .quad   0x1001000000004118
        .quad   0x100100000000411c
        .quad   0x1001000000004120
        .quad   0x1001000000004124
        .quad   0x1001000000004128
        .quad   0x100100000000412c
        .quad   0x0000000000000000
        .quad   0x0101000000000014
        .quad   0x0041000000000000
        .quad   0x00810000000f0008
        .quad   0x0000000000000000
        .quad   0x0000000000000000
        .quad   0x0000000000000000
        .quad   0x0000000000000000
