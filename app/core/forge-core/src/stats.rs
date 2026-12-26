//! 검증 통계: 통과율의 Wilson 구간과 짝지은 전후 비교(McNemar 정확 검정).
//!
//! 물리와 무관한 순수 함수라 `physics` 기능 없이도 빌드·시험된다. 이미 나온 통과/실패 판정을
//! 세기만 하고 시뮬은 건드리지 않는다.
//!
//! **읽는 법.** 구간과 p 값의 모집단은 "흔든 시뮬 모델"이다 — 실제 로봇에 대해서는 아무것도 말하지
//! 않는다. 또 이항 분포는 표본이 서로 독립일 때의 식인데, 번호가 이어진 모델 씨앗은 흔든 값들이
//! 격자를 이뤄 독립이 아니다(`sim::learn` 의 씨앗 대역 설명). 그런 씨앗에서 낸 구간은 참고용이다.

/// 양쪽 95% 구간의 정규 분위수.
pub const Z95: f64 = 1.959_963_984_540_054;

/// 유의 수준 기본값(양쪽).
pub const ALPHA: f64 = 0.05;

/// 이항 비율의 Wilson 점수 구간 `(아래, 위)`. `total == 0` 이면 `(0, 1)`.
pub fn wilson_interval(passed: usize, total: usize, z: f64) -> (f64, f64) {
    if total == 0 {
        return (0.0, 1.0);
    }
    let passed = passed.min(total);
    let n = total as f64;
    let p = passed as f64 / n;
    let z2 = z * z;
    let denom = 1.0 + z2 / n;
    let center = (p + z2 / (2.0 * n)) / denom;
    let half = z * (p * (1.0 - p) / n + z2 / (4.0 * n * n)).sqrt() / denom;
    // 끝 값은 수식으로는 정확히 0·1 이지만 반올림 오차가 남는다.
    let lo = if passed == 0 {
        0.0
    } else {
        (center - half).max(0.0)
    };
    let hi = if passed == total {
        1.0
    } else {
        (center + half).min(1.0)
    };
    (lo, hi)
}

/// 같은 씨앗으로 전후를 돌린 2×2 표.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PairedCounts {
    /// 전후 모두 통과.
    pub both_passed: usize,
    /// 전에는 실패, 후에는 통과(나아짐).
    pub improved: usize,
    /// 전에는 통과, 후에는 실패(나빠짐).
    pub worsened: usize,
    /// 전후 모두 실패.
    pub both_failed: usize,
}

impl PairedCounts {
    /// 같은 순서(같은 씨앗)의 전후 판정에서 센다. 길이가 다르면 `None`.
    pub fn from_pairs(before: &[bool], after: &[bool]) -> Option<Self> {
        if before.len() != after.len() {
            return None;
        }
        let mut c = Self {
            both_passed: 0,
            improved: 0,
            worsened: 0,
            both_failed: 0,
        };
        for (b, a) in before.iter().zip(after) {
            match (b, a) {
                (true, true) => c.both_passed += 1,
                (false, true) => c.improved += 1,
                (true, false) => c.worsened += 1,
                (false, false) => c.both_failed += 1,
            }
        }
        Some(c)
    }

    /// 짝의 수.
    pub fn total(&self) -> usize {
        self.both_passed + self.improved + self.worsened + self.both_failed
    }

    /// 전후 판정이 갈린 짝의 수.
    pub fn discordant(&self) -> usize {
        self.improved + self.worsened
    }

    /// McNemar 정확 검정의 양쪽 p 값.
    pub fn p_value(&self) -> f64 {
        mcnemar_exact(self.improved, self.worsened)
    }

    /// 유의 수준 `alpha` 에서의 판정.
    pub fn verdict(&self, alpha: f64) -> PairedVerdict {
        if self.p_value() >= alpha || self.improved == self.worsened {
            PairedVerdict::Unclear
        } else if self.improved > self.worsened {
            PairedVerdict::Better
        } else {
            PairedVerdict::Worse
        }
    }
}

/// 짝 비교의 판정.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PairedVerdict {
    /// 유의하게 나아졌다.
    Better,
    /// 유의하게 나빠졌다.
    Worse,
    /// 이 표본으로는 구분할 수 없다.
    Unclear,
}

impl PairedVerdict {
    /// JSON·로그용 이름.
    pub fn name(self) -> &'static str {
        match self {
            Self::Better => "better",
            Self::Worse => "worse",
            Self::Unclear => "unclear",
        }
    }
}

/// McNemar 정확(이항) 검정의 양쪽 p 값: 갈린 짝 `improved + worsened` 개가 반반이라는 가설 아래
/// 지금만큼 또는 더 치우칠 확률. 갈린 짝이 없으면 1.
pub fn mcnemar_exact(improved: usize, worsened: usize) -> f64 {
    let n = improved + worsened;
    if n == 0 {
        return 1.0;
    }
    let k = improved.min(worsened);
    // P(X <= k), X ~ Binomial(n, 1/2). 로그로 쌓아 큰 n 에서도 넘치지 않는다.
    let mut ln_term = -(n as f64) * std::f64::consts::LN_2; // i = 0
    let mut tail = ln_term.exp();
    for i in 1..=k {
        ln_term += ((n - i + 1) as f64).ln() - (i as f64).ln();
        tail += ln_term.exp();
    }
    (2.0 * tail).min(1.0)
}

/// p 값을 사람이 읽는 글자열로: `p=0.12` · `p=0.0031` · `p<0.001` · `p=1`.
///
/// 0.001 이상은 유효숫자 두 자리, 그 아래는 `p<0.001`, 반올림해 1 이 되는 값(0.995 이상)은 `p=1`.
/// CLI 와 앱이 같은 글자를 보이도록 여기 한 곳에서만 만든다.
pub fn p_text(p: f64) -> String {
    if p.is_nan() {
        return "p=?".to_string();
    }
    if p < 0.001 {
        return "p<0.001".to_string();
    }
    if p >= 0.995 {
        return "p=1".to_string();
    }
    // 유효숫자 두 자리: 0.1 이상은 소수 둘째, 0.01 이상은 셋째, 그 아래는 넷째 자리까지.
    let decimals = if p >= 0.1 {
        2
    } else if p >= 0.01 {
        3
    } else {
        4
    };
    let text = format!("{p:.decimals$}");
    // 0.0996 처럼 반올림으로 자리가 올라간 값은 한 자리 줄인다("0.100" → "0.10").
    let digits = text.trim_start_matches("0.").trim_start_matches('0').len();
    if digits > 2 {
        format!("p={}", &text[..text.len() - 1])
    } else {
        format!("p={text}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn close(a: f64, b: f64) -> bool {
        (a - b).abs() < 1e-9
    }

    #[test]
    fn wilson_matches_reference_values() {
        // 기준값: scipy.stats.binomtest(k, n).proportion_ci(method="wilson") (연속성 보정 없음)
        let cases: [(usize, usize, f64, f64); 7] = [
            (89, 100, 0.8136870350, 0.9374580364),
            (81, 100, 0.7222115462, 0.8748524849),
            (77, 100, 0.6784561698, 0.8415673412),
            (95, 100, 0.8882495308, 0.9784563208),
            (0, 60, 0.0, 0.0601718521),
            (60, 60, 0.9398281479, 1.0),
            (1, 1, 0.2065493144, 1.0),
        ];
        for (k, n, lo, hi) in cases {
            let (a, b) = wilson_interval(k, n, Z95);
            assert!(close(a, lo) && close(b, hi), "{k}/{n}: {a:.10} {b:.10}");
        }
        assert_eq!(wilson_interval(0, 0, Z95), (0.0, 1.0));
    }

    #[test]
    fn mcnemar_matches_reference_values() {
        // 기준값: scipy.stats.binomtest(min, n, 0.5).pvalue
        let cases: [(usize, usize, f64); 9] = [
            (0, 0, 1.0),
            (5, 5, 1.0),
            (5, 0, 0.0625),
            (6, 0, 0.03125),
            (3, 11, 0.057373046875),
            (1, 9, 0.021484375),
            (20, 2, 0.00012111663818359375),
            (8, 2, 0.109375),
            (300, 200, 8.940066542253291e-06),
        ];
        for (c, b, p) in cases {
            let got = mcnemar_exact(c, b);
            assert!(
                (got - p).abs() <= 1e-12 + 1e-9 * p,
                "{c},{b}: {got:e} vs {p:e}"
            );
            assert_eq!(got.to_bits(), mcnemar_exact(b, c).to_bits(), "대칭");
        }
    }

    #[test]
    fn paired_counts_and_verdict() {
        let before = [true, true, false, false, true];
        let after = [true, false, true, false, true];
        let c = PairedCounts::from_pairs(&before, &after).unwrap();
        assert_eq!(
            c,
            PairedCounts {
                both_passed: 2,
                improved: 1,
                worsened: 1,
                both_failed: 1
            }
        );
        assert_eq!((c.total(), c.discordant()), (5, 2));
        assert_eq!(c.verdict(ALPHA), PairedVerdict::Unclear);
        assert!(PairedCounts::from_pairs(&before, &after[..4]).is_none());
        let better = PairedCounts {
            both_passed: 70,
            improved: 20,
            worsened: 2,
            both_failed: 8,
        };
        assert_eq!(better.verdict(ALPHA), PairedVerdict::Better);
        let worse = PairedCounts {
            both_passed: 70,
            improved: 1,
            worsened: 9,
            both_failed: 20,
        };
        assert_eq!(worse.verdict(ALPHA), PairedVerdict::Worse);
        let edge = PairedCounts {
            both_passed: 50,
            improved: 5,
            worsened: 0,
            both_failed: 5,
        };
        assert_eq!(edge.verdict(ALPHA), PairedVerdict::Unclear); // p = 0.0625
    }

    #[test]
    fn p_text_uses_two_significant_digits() {
        assert_eq!(p_text(0.11531829833984375), "p=0.12");
        assert_eq!(p_text(0.057373046875), "p=0.057");
        assert_eq!(p_text(0.03125), "p=0.031");
        assert_eq!(p_text(0.0031), "p=0.0031");
        assert_eq!(p_text(0.00012111663818359375), "p<0.001");
        assert_eq!(p_text(0.0), "p<0.001");
        assert_eq!(p_text(1.0), "p=1");
        // 경계: 자리가 올라가는 반올림과 1 에 붙는 값.
        assert_eq!(p_text(0.0996), "p=0.10");
        assert_eq!(p_text(0.00996), "p=0.010");
        assert_eq!(p_text(0.000996), "p<0.001");
        assert_eq!(p_text(0.1), "p=0.10");
        assert_eq!(p_text(0.994), "p=0.99");
        assert_eq!(p_text(0.9999), "p=1");
        assert_eq!(p_text(f64::NAN), "p=?");
    }

    #[test]
    fn intervals_and_p_values_stay_in_range() {
        for n in 1..=40usize {
            let mut last = (0.0, 0.0);
            for k in 0..=n {
                let (lo, hi) = wilson_interval(k, n, Z95);
                let p = k as f64 / n as f64;
                assert!(0.0 <= lo && lo <= p && p <= hi && hi <= 1.0, "{k}/{n}");
                assert!(k == 0 || (lo > last.0 && hi > last.1), "{k}/{n} 단조");
                last = (lo, hi);
            }
            assert_eq!(wilson_interval(0, n, Z95).0, 0.0);
            assert_eq!(wilson_interval(n, n, Z95).1, 1.0);
        }
        for improved in 0..=30usize {
            for worsened in 0..=30usize {
                let p = mcnemar_exact(improved, worsened);
                assert!(p > 0.0 && p <= 1.0, "{improved},{worsened}: {p}");
            }
        }
        // 갈린 짝이 다섯 이하면 어느 쪽으로 몰려도 유의하지 않다.
        for improved in 0..=5usize {
            let c = PairedCounts {
                both_passed: 10,
                improved,
                worsened: 5 - improved,
                both_failed: 10,
            };
            assert_eq!(c.verdict(ALPHA), PairedVerdict::Unclear);
        }
        // 큰 표본에서도 넘치지 않는다.
        assert!(mcnemar_exact(5000, 4000) > 0.0);
        assert_eq!(mcnemar_exact(5000, 5000), 1.0);
    }
}
