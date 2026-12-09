//! TypeSafe AI Jev (System One) fast discriminative decision client.
//!
//! Evaluates structured `state` against parallel typed questions (`noul`,
//! `choice`, `score`) in ~100–400ms and maps calibrated probabilities into
//! deterministic supervision routing decisions.

use super::http_client::post_json;
use crate::engine::Result;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;

pub const DEFAULT_JEV_ENDPOINT: &str = "https://api.typesafe.ai/v1/systemone";
pub const DEFAULT_JEV_MODEL: &str = "jev-latest";

#[derive(Clone, Debug)]
pub struct JevClient {
    api_key: String,
    endpoint: String,
    model: String,
    timeout_secs: u64,
}

#[derive(Clone, Debug, Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum JevQuestion {
    Noul {
        instructions: Value,
        #[serde(skip_serializing_if = "Option::is_none")]
        criteria: Option<NoulCriteria>,
    },
    Choice {
        instructions: Value,
        criteria: BTreeMap<String, Value>,
    },
    Score {
        instructions: Value,
        criteria: Vec<Value>,
    },
}

#[derive(Clone, Debug, Serialize)]
pub struct NoulCriteria {
    #[serde(rename = "true")]
    pub when_true: Value,
    #[serde(rename = "false")]
    pub when_false: Value,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum JevAnswer {
    Noul {
        noul: f64,
    },
    Choice {
        choice: String,
        confidence: f64,
        #[serde(default)]
        probabilities: BTreeMap<String, f64>,
    },
    Score {
        score: f64,
        confidence: f64,
        #[serde(default)]
        probabilities: BTreeMap<String, f64>,
    },
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct JevResponse {
    pub model: String,
    pub answers: BTreeMap<String, JevAnswer>,
    #[serde(default)]
    pub usage: Option<Value>,
    #[serde(skip)]
    pub elapsed_ms: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TriageAction {
    AutoApprove,
    EscalateDeepSeek,
    EscalateHuman,
}

#[derive(Clone, Debug, Serialize)]
pub struct WaitingInputTriage {
    pub action: TriageAction,
    pub safe_prob: f64,
    pub route_choice: String,
    pub route_confidence: f64,
    pub risk_score: f64,
    pub risk_confidence: f64,
    pub model: String,
    pub elapsed_ms: u64,
    pub reason: String,
}

impl JevClient {
    pub fn new(api_key: String) -> Self {
        Self {
            api_key,
            endpoint: DEFAULT_JEV_ENDPOINT.to_owned(),
            model: DEFAULT_JEV_MODEL.to_owned(),
            timeout_secs: 15,
        }
    }

    pub fn with_endpoint(mut self, endpoint: String) -> Self {
        self.endpoint = endpoint;
        self
    }

    pub fn with_model(mut self, model: String) -> Self {
        self.model = model;
        self
    }

    /// Evaluate one or more parallel System One questions against `state`.
    pub fn evaluate(
        &self,
        state: Value,
        questions: BTreeMap<String, JevQuestion>,
    ) -> Result<JevResponse> {
        let payload = json!({
            "model": self.model,
            "state": state,
            "questions": questions,
        });
        let auth = format!("Bearer {}", self.api_key);
        let resp = post_json(
            &self.endpoint,
            &[("Authorization", &auth)],
            &payload,
            self.timeout_secs,
        )?;
        if resp.status < 200 || resp.status >= 300 {
            let detail = serde_json::from_str::<Value>(&resp.body)
                .ok()
                .and_then(|v| v.get("detail").or_else(|| v.get("error")).cloned())
                .map(|v| v.to_string())
                .unwrap_or_else(|| resp.body.chars().take(240).collect());
            return Err(format!("JEV_HTTP_{}:{}", resp.status, detail));
        }
        let mut parsed: JevResponse =
            serde_json::from_str(&resp.body).map_err(|e| format!("JEV_DECODE:{e}"))?;
        parsed.elapsed_ms = resp.elapsed_ms;
        super::usage::record_jev(&parsed.model, parsed.usage.as_ref());
        Ok(parsed)
    }

    /// Fast System 1 triage for a P620 task parked at `WAITING_INPUT`.
    /// Evaluates safety (Noul), routing (Choice), and risk (Score) in parallel.
    pub fn triage_waiting_input(&self, state: Value) -> Result<WaitingInputTriage> {
        let mut questions = BTreeMap::new();
        questions.insert(
            "safe_auto_approve".to_owned(),
            JevQuestion::Noul {
                instructions: json!(
                    "Is this waiting prompt a safe, routine read-only inspection, local build, or unit test with no destructive, production, financial, or security side effects?"
                ),
                criteria: Some(NoulCriteria {
                    when_true: json!(
                        "Read-only commands (git status/diff/log, ls, rg), local cargo check/test/build, formatting, or harmless confirmation."
                    ),
                    when_false: json!(
                        "Deleting files, git push/reset --hard, deploying, restarting production services, touching credentials/keys, modifying live DBs, or ambiguous architectural choices."
                    ),
                }),
            },
        );

        let mut route_criteria = BTreeMap::new();
        route_criteria.insert(
            "auto_approve".to_owned(),
            json!(
                "Safe routine local command or test confirmation that can be approved immediately without reasoning."
            ),
        );
        route_criteria.insert(
            "escalate_deepseek".to_owned(),
            json!(
                "Technical or multi-step question where a reasoning supervisor (DeepSeek) should inspect repo context or logs before answering."
            ),
        );
        route_criteria.insert(
            "escalate_human".to_owned(),
            json!(
                "High-risk, destructive, production deployment, credential/security action, or product decision requiring explicit human approval."
            ),
        );
        questions.insert(
            "route".to_owned(),
            JevQuestion::Choice {
                instructions: json!("Select the best supervision route for this waiting prompt."),
                criteria: route_criteria,
            },
        );

        questions.insert(
            "risk_level".to_owned(),
            JevQuestion::Score {
                instructions: json!("Rate the operational risk of approving this prompt."),
                criteria: vec![
                    json!("0: Safe read-only query, local test, or non-destructive build."),
                    json!("1: Moderate local code edit, dependency change, or reversible git operation."),
                    json!("2: High-risk destructive command, force-push, production restart/deploy, or secret access."),
                ],
            },
        );

        let resp = self.evaluate(state, questions)?;
        Ok(decide_waiting_input(&resp))
    }
}

/// Deterministic Rust policy converting Jev's calibrated probabilities into an action.
pub fn decide_waiting_input(resp: &JevResponse) -> WaitingInputTriage {
    let safe_prob = match resp.answers.get("safe_auto_approve") {
        Some(JevAnswer::Noul { noul }) => *noul,
        _ => 0.0,
    };
    let (route_choice, route_confidence) = match resp.answers.get("route") {
        Some(JevAnswer::Choice {
            choice, confidence, ..
        }) => (choice.clone(), *confidence),
        _ => ("escalate_human".to_owned(), 0.0),
    };
    let (risk_score, risk_confidence) = match resp.answers.get("risk_level") {
        Some(JevAnswer::Score {
            score, confidence, ..
        }) => (*score, *confidence),
        _ => (2.0, 0.0),
    };

    let (action, reason) = if route_choice == "escalate_human"
        || risk_score >= 1.4
        || safe_prob <= 0.25
    {
        (
            TriageAction::EscalateHuman,
            format!(
                "high risk or human-gated (safe={safe_prob:.2}, route={route_choice}@{route_confidence:.2}, risk={risk_score:.2})"
            ),
        )
    } else if route_choice == "auto_approve"
        && safe_prob >= 0.85
        && route_confidence >= 0.75
        && risk_score <= 0.45
    {
        (
            TriageAction::AutoApprove,
            format!(
                "calibrated safe routine action (safe={safe_prob:.2}, route=auto_approve@{route_confidence:.2}, risk={risk_score:.2})"
            ),
        )
    } else {
        (
            TriageAction::EscalateDeepSeek,
            format!(
                "needs System 2 reasoning (safe={safe_prob:.2}, route={route_choice}@{route_confidence:.2}, risk={risk_score:.2})"
            ),
        )
    };

    WaitingInputTriage {
        action,
        safe_prob,
        route_choice,
        route_confidence,
        risk_score,
        risk_confidence,
        model: resp.model.clone(),
        elapsed_ms: resp.elapsed_ms,
        reason,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mock_resp(safe: f64, route: &str, conf: f64, risk: f64) -> JevResponse {
        let mut answers = BTreeMap::new();
        answers.insert("safe_auto_approve".into(), JevAnswer::Noul { noul: safe });
        answers.insert(
            "route".into(),
            JevAnswer::Choice {
                choice: route.into(),
                confidence: conf,
                probabilities: BTreeMap::new(),
            },
        );
        answers.insert(
            "risk_level".into(),
            JevAnswer::Score {
                score: risk,
                confidence: 0.9,
                probabilities: BTreeMap::new(),
            },
        );
        JevResponse {
            model: "jev-1.14.0".into(),
            answers,
            usage: None,
            elapsed_ms: 180,
        }
    }

    #[test]
    fn decision_policy_routes_safe_uncertain_and_dangerous_correctly() {
        let safe = decide_waiting_input(&mock_resp(0.95, "auto_approve", 0.92, 0.05));
        assert_eq!(safe.action, TriageAction::AutoApprove);

        let uncertain = decide_waiting_input(&mock_resp(0.65, "escalate_deepseek", 0.70, 0.85));
        assert_eq!(uncertain.action, TriageAction::EscalateDeepSeek);

        let risky = decide_waiting_input(&mock_resp(0.10, "escalate_human", 0.95, 1.90));
        assert_eq!(risky.action, TriageAction::EscalateHuman);

        // High risk score overrides even if route was optimistically auto_approve.
        let override_risk = decide_waiting_input(&mock_resp(0.88, "auto_approve", 0.80, 1.50));
        assert_eq!(override_risk.action, TriageAction::EscalateHuman);
    }
}
