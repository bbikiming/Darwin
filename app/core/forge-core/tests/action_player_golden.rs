//! 펌웨어 재생기 이식본([`forge_core::motion::action_player`])을 C 기준값과 대조한다.
//!
//! 기준값(`tests/data/op2_reference_golden.txt`)은 `scripts/sim/motiontest.c` 가 낸 것이다.
//! 그 도구는 펌웨어 `Action::Process()` 를 C 로 옮긴 것이고, 페이지마다 틱 수와
//! "틱마다 20개 관절의 목표값·게인"의 FNV-1a 해시를 찍는다. 여기서는 물리 없이
//! 재생기만 돌려 그 두 값이 한 자리도 다르지 않은지 본다. 모든 플랫폼에서 돈다.

use forge_core::motion::action_player::{ActionPlayer, NUM_JOINT_SLOTS};

const GOLDEN: &str = include_str!("data/op2_reference_golden.txt");
const MOTION_BIN: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../../research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin"
);

/// 기준값 파일의 한 줄: 페이지, 재생 틱 수, 목표값 해시.
struct Expected {
    page: usize,
    ticks: u64,
    hash: u64,
}

fn scenarios() -> Vec<(String, Vec<usize>, Vec<Expected>)> {
    let mut out: Vec<(String, Vec<usize>, Vec<Expected>)> = Vec::new();
    for line in GOLDEN.lines() {
        let mut f = line.split_whitespace();
        match f.next() {
            Some("SCENARIO") => {
                let start = f.next().expect("start pose").to_string();
                let pages = f.map(|p| p.parse().expect("page number")).collect();
                out.push((start, pages, Vec::new()));
            }
            Some("GOLD") => {
                let page = f.next().expect("page").parse().expect("page number");
                let ticks = f.next().expect("ticks").parse().expect("tick count");
                let hash = u64::from_str_radix(f.next().expect("hash"), 16).expect("hex hash");
                out.last_mut()
                    .expect("GOLD after SCENARIO")
                    .2
                    .push(Expected { page, ticks, hash });
            }
            _ => {}
        }
    }
    out
}

#[test]
fn player_matches_firmware_port_tick_for_tick() {
    let bin = std::fs::read(MOTION_BIN).expect("official motion_4096.bin");
    let all = scenarios();
    assert_eq!(all.len(), 22, "기준값 파일의 시나리오 수");

    for (start, pages, expected) in &all {
        let mut player = ActionPlayer::new(&bin).expect("131072-byte motion file");
        if start != "stand" {
            // 엎드림·누움 시나리오는 walkready(9)의 첫 스텝 자세에서 시작한다.
            let pose = player.page(9).expect("walkready page");
            for id in 1..NUM_JOINT_SLOTS {
                if pose.position[0][id] & 0x4000 == 0 {
                    player.values[id] = pose.position[0][id];
                }
            }
        }
        assert_eq!(pages.len(), expected.len(), "{start} {pages:?}");
        for (page, want) in pages.iter().zip(expected) {
            assert_eq!(*page, want.page);
            assert!(player.start(*page), "page {page} 재생 시작");
            let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
            let mut ticks = 0u64;
            while player.is_playing() && ticks < 20_000 {
                player.process();
                for id in 1..NUM_JOINT_SLOTS {
                    let value = player.values[id];
                    for byte in [
                        (value & 0xff) as u8,
                        (value >> 8) as u8,
                        (player.p_gain[id] & 0xff) as u8,
                        (player.p_gain[id] >> 8) as u8,
                    ] {
                        hash ^= u64::from(byte);
                        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
                    }
                }
                ticks += 1;
            }
            assert_eq!(ticks, want.ticks, "{start} {pages:?} page {page}: 틱 수");
            assert_eq!(
                hash, want.hash,
                "{start} {pages:?} page {page}: 목표값 해시"
            );
        }
    }
}
