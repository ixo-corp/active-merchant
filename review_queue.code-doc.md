# ixopay-ai-code-doc-agent Human Review Queue

**Generated:** 2026-12-08 12:26 UTC  
**Repo:** `target-repo`  

Files in this list require a developer to review before merging.
A file appears here when one or more of these is true:

- **SECRETS DETECTED** - secret scanning found credentials or tokens; the LLM
  never read this file. A developer must review and rotate any exposed secrets.
- **AI-Modifiable: No** - the LLM identified patterns that make the file
  unsuitable for automated modification (raw crypto, session handling, etc.)
- **Secret override** - documented under an operator secret override; the
  detected secret is still in the file

`Complexity: High`, `TODO(security)` and `TODO(risk)` are **informational** and
do NOT by themselves put a file here. Grep for them if you want to prioritise
follow-up, but they do not block AI modification on their own.

## Human override protocol (v2.7.0+)

Each file entry below carries a pre-populated `override` block. If a human
reviewer determines a flagged file is actually safe to modify, they fill in the
three fields - `override: "true"`, `override_date: "mm/dd/yyyy"`, `override_initials: "XX"`.
Downstream agents (planner, backend, etc.) may treat a complete, well-formed
`override: "true"` entry as explicit human approval to modify the file despite
the agent's flag.

Any field left blank or malformed means the override is not in effect.
`override: "false"` means the human reviewed and agreed with the agent's flag.
Whatever you write under a file's entry (the override block, a note on its
own line, even a damaged block) is kept, unchanged, across agent re-runs;
only a complete, well-formed entry is in effect. The agent rewrites only its own
lines at the top of an entry (`- **Status:**`, `- **Reason:**` and the like).
A file it no longer flags keeps its entry under "No longer flagged".
See `AGENTS.md` for the downstream contract.

---

## Not Suitable for AI Modification (1 file)

> Do not use an AI coding agent to modify these files without developer
> review first. The generated documentation should still be accurate -
> verify it, but leave the code untouched.

### `lib/active_merchant/billing/gateways/airwallex.rb`
- **Complexity:** High
- **Reason:** PCI-scope data handling: add_card() reads raw PAN and CVC — 'number' => card.number.to_s and post['payment_method']['card']['cvc'] = card.verification_value; plus direct payment-processor integration in commit() via ssl_post to Airwallex Payment Intents API with hand-built wire payload. Documented a file type not listed in the instructions (.rb) (e.g. airwallex.rb); confirm it should be documented and add a verdict to Appendix A (#501).

```override
# Human review fields - fill in to override this file's review status.
# Downstream agents may treat override: "true" with a valid date and
# initials as explicit human approval to modify this file. What you
# write here is kept across agent re-runs; only a complete, valid
# entry is in effect.
override: "true"           # Set to "true" or "false"
override_date: "12/08/2026"      # Format: mm/dd/yyyy
override_initials: "DS"  # Two alpha characters (e.g. "TU")
```

