use super::*;
use serde_json::{Value, json};

#[test]
fn engine_state_is_rebuilt_from_decoded_accounts() {
    let fixture = vec![JsonAccount {
        address: "0x1000000000000000000000000000000000000001".into(),
        balance: "0x2a".into(),
        nonce: 7,
        code: "0x00".into(),
        storage: vec![["0x01".into(), "0x02".into()]],
    }];
    let accounts = decode_accounts(&fixture);
    drop(fixture);

    for _ in 0..2 {
        let cache = build_cache(&accounts);
        let account = &cache[&accounts[0].address];
        assert_eq!(account.info.balance, U256::from(42));
        assert_eq!(account.info.nonce, 7);
        assert_eq!(account.storage.get(&parse_h256("0x01")), Some(&U256::from(2)));
    }
}

#[test]
fn failure_record_escapes_strings() {
    let text = "quote \" backslash \\ newline \n";
    let opts = Opts {
        workload: "unused".into(),
        engine: text.into(),
        mode: "warm".into(),
        warmup: 0,
        min_samples: 1,
        max_samples: 1,
        target_ms: 0,
    };
    let workload: JsonWorkload = serde_json::from_value(json!({
        "name": text,
        "hardfork": text,
        "block": {
            "number": "0x1", "timestamp": "0x1", "coinbase": "0x00", "basefee": "0x0",
            "prevrandao": "0x00", "gas_limit": "0x1", "chain_id": "0x1"
        },
        "accounts": [],
        "tx": {
            "caller": "0x00", "to": "0x00", "value": "0x0", "input": "0x",
            "gas_limit": "0x1", "gas_price": "0x0", "nonce": 0
        }
    }))
    .unwrap();

    let record: Value = serde_json::from_str(&failure_record(&opts, &workload, "failed", 3, text)).unwrap();
    for field in ["engine", "workload", "hardfork", "reason"] {
        assert_eq!(record[field], text);
    }
    assert_eq!(record["status"], "failed");
    assert_eq!(record["gas_used"], 3);
}

#[test]
fn warmup_count_never_exceeds_request() {
    assert_eq!(warmup_count(0, 1_000_000), 0);
    assert_eq!(warmup_count(1, 1_000_000_000), 1);
    assert_eq!(warmup_count(20, 1_000_000_000), 2);
    assert_eq!(warmup_count(20, 100_000_000), 5);
    assert_eq!(warmup_count(20, 0), 20);
}
