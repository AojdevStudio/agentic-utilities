//! Typed human operations on the private wire. No variant can hold a secret
//! value. Values enter the daemon through a passed descriptor.

use super::meta::SecretMeta;
use serde::{Deserialize, Serialize};
use std::fmt;

/// Where the daemon reads a new value from. Never the value itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ValueSource {
    /// A passed pipe or file. The daemon reads it to end of file.
    InputFd,
    /// The passed terminal. The daemon prompts with echo off.
    TtyPrompt,
}

/// An edit keeps the stored value unless it names a source for a new one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ValueChange {
    Keep,
    Replace(ValueSource),
}

/// One existing secret, by id or by key with an optional project filter.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum SecretSelector {
    Id {
        id: String,
    },
    Key {
        key: String,
        project: Option<String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub(crate) enum Operation {
    /// Creates a secret. Refused when the key already exists in the project.
    Add {
        project: String,
        key: String,
        note: Option<String>,
        value: ValueSource,
    },
    Reveal {
        secret: SecretSelector,
    },
    Copy {
        secret: SecretSelector,
    },
    Edit {
        secret: SecretSelector,
        new_key: Option<String>,
        note: Option<String>,
        value: ValueChange,
    },
    Delete {
        secret: SecretSelector,
    },
}

/// What one passed descriptor is for, in the order the client sends them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FdRole {
    Terminal,
    ValueInput,
}

impl Operation {
    /// The descriptors this operation takes, in the order the client sends them.
    pub(crate) fn roles(&self) -> &'static [FdRole] {
        use FdRole::{Terminal, ValueInput};
        match self {
            Self::Add {
                value: ValueSource::InputFd,
                ..
            } => &[ValueInput],
            Self::Add {
                value: ValueSource::TtyPrompt,
                ..
            }
            | Self::Reveal { .. }
            | Self::Copy { .. }
            | Self::Delete { .. }
            | Self::Edit {
                value: ValueChange::Keep | ValueChange::Replace(ValueSource::TtyPrompt),
                ..
            } => &[Terminal],
            Self::Edit {
                value: ValueChange::Replace(ValueSource::InputFd),
                ..
            } => &[Terminal, ValueInput],
        }
    }

    /// The audit verb.
    pub(crate) fn verb(&self) -> &'static str {
        match self {
            Self::Add { .. } => "add",
            Self::Reveal { .. } => "reveal",
            Self::Copy { .. } => "copy",
            Self::Edit { .. } => "edit",
            Self::Delete { .. } => "delete",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "outcome", rename_all = "snake_case")]
pub(crate) enum Outcome {
    Added {
        meta: SecretMeta,
    },
    Edited {
        meta: SecretMeta,
    },
    Deleted {
        id: String,
        key: String,
    },
    Revealed {
        key: String,
    },
    /// Written to the terminal as OSC 52. The terminal cannot confirm delivery.
    CopySent {
        key: String,
    },
}

/// Why a passed descriptor set was refused.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum DescriptorProblem {
    /// More rights than any operation takes, rights after the first byte,
    /// or a foreign control message.
    Malformed,
    WrongCount {
        expected: u8,
        received: u8,
    },
    NotATerminal,
    NotReadWrite,
    WrongOwner,
    /// The terminal is not the requesting process's controlling terminal.
    NotControlling,
    /// The requesting process is not in the terminal's foreground process group.
    NotForeground,
    /// A value input must be a pipe or file, not a terminal.
    ValueInputIsTerminal,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "refusal", rename_all = "snake_case")]
pub(crate) enum Refusal {
    NotFound {
        key: String,
    },
    Ambiguous {
        key: String,
        count: u32,
    },
    ProjectNotFound {
        query: String,
    },
    ProjectAmbiguous {
        query: String,
    },
    AlreadyExists {
        key: String,
        id: String,
    },
    Descriptors {
        problem: DescriptorProblem,
    },
    #[serde(rename = "approval_cancelled", alias = "cancelled")]
    Cancelled,
    InvalidValue {
        reason: String,
    },
    /// The provider trims keys and caps them at 500 characters, so a key it
    /// would change or refuse is refused here.
    InvalidKey {
        key: String,
    },
    VaultFailed {
        operation: String,
    },
    /// The provider call did not finish cleanly. The vault may or may not hold the change.
    WriteUncertain {
        operation: String,
    },
    NothingToChange,
    /// The daemon audit log could not record the request, so nothing ran.
    AuditFailed,
    /// The terminal stopped working mid-operation.
    TerminalFailed,
}

impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotFound { key } => write!(f, "no secret with key '{key}'"),
            Self::Ambiguous { key, count } => write!(
                f,
                "{count} secrets are named '{key}'. Narrow with --project"
            ),
            Self::ProjectNotFound { query } => write!(f, "no project named '{query}'"),
            Self::ProjectAmbiguous { query } => {
                write!(f, "ambiguous project name '{query}'. Use the UUID")
            }
            Self::AlreadyExists { key, id } => write!(
                f,
                "'{key}' already exists in that project ({id}). Use hush edit to replace its value"
            ),
            Self::Descriptors { problem } => write!(f, "refused terminal or input: {problem:?}"),
            Self::Cancelled => write!(f, "cancelled"),
            Self::InvalidValue { reason } => write!(f, "invalid value: {reason}"),
            Self::InvalidKey { key } => write!(
                f,
                "invalid key {key:?}. Keys need 1 to 500 characters and cannot start or end with whitespace"
            ),
            Self::VaultFailed { operation } => write!(f, "vault {operation} failed"),
            Self::WriteUncertain { operation } => write!(
                f,
                "vault {operation} did not finish cleanly. The change may or may not exist. \
Check `hush list` before trying again"
            ),
            Self::NothingToChange => {
                write!(f, "nothing to change. Pass --new-key, --note, or --stdin")
            }
            Self::AuditFailed => write!(f, "the daemon audit log failed, so nothing ran"),
            Self::TerminalFailed => write!(f, "the terminal stopped responding"),
        }
    }
}

#[test]
fn cancellation_writes_the_published_wire_name_and_reads_both_spellings() {
    let published = r#"{"refusal":"approval_cancelled"}"#;
    assert_eq!(
        serde_json::to_string(&Refusal::Cancelled).unwrap(),
        published
    );
    for message in [published, r#"{"refusal":"cancelled"}"#] {
        assert_eq!(
            serde_json::from_str::<Refusal>(message).unwrap(),
            Refusal::Cancelled
        );
    }
}
