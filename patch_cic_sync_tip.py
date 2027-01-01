"""The RPC client in chia-blockchain 2.7.6 raises ResponseFailureError for an
unspent coin where older clients returned None; skip the lookup for an unspent
coin so cic sync completes, and fail the build if the custody sync code changed.
"""

import sys
from pathlib import Path

import cic.cli.sync_commands as sync_commands

OLD = (
    "                latest_spend: Optional[CoinSpend] = await node_client.get_puzzle_and_solution(\n"
    "                    current_coin_record.coin.name(), current_coin_record.spent_block_index\n"
    "                )\n"
)
NEW = (
    "                latest_spend: Optional[CoinSpend] = None\n"
    "                if current_coin_record.spent_block_index != 0:\n"
    "                    latest_spend = await node_client.get_puzzle_and_solution(\n"
    "                        current_coin_record.coin.name(), current_coin_record.spent_block_index\n"
    "                    )\n"
)

path = Path(sync_commands.__file__)
src = path.read_text()
if src.count(OLD) != 1:
    sys.exit(f"patch_cic_sync_tip: expected exactly one tip lookup in {path}; custody sync code changed")
path.write_text(src.replace(OLD, NEW))
print(f"patch_cic_sync_tip: patched {path}")
