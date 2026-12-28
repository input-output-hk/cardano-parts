#!/usr/bin/env nix-shell
#!nix-shell -i python -p python3Packages.docopt

"""setup-delegation-accounts

Usage:
    setup-delegation-accounts [--print-only] [--testnet-magic INT] [--signing-key-file FILE] [--wallet-mnemonic FILE] --num-accounts INT [--delegation-amount INT]

Options:
    -h --help                    Show this screen
    -p --print-only              Print sql for creation of faucet_stake_addr and faucet_deleg_addr tables only, submit no transactions
    -t --testnet-magic <INT>     Testnet Magic
    -s --signing-key-file <FILE> Signing Key
    -w --wallet-mnemonic <FILE>  mnemonic file cardano-address uses
    -n --num-accounts <INT>      Number of accounts to setup delegation
    -d --delegation-amount <INT> Set the amount of the pool delegations in lovelace; defaults to 10M ADA

Environment:
    UNSTABLE=true selects cardano-cli-ng. USE_SHELL_BINS=true takes precedence and uses cardano-cli.
    ERA_CMD overrides the node era for transactions (conway, dijkstra or latest).
    SQL generation with --print-only does not query a node.

"""
import json
import os
import subprocess
import tempfile
from docopt import docopt
from lib import cli
from pathlib import Path

arguments = docopt(__doc__, version='setup-delegation-accounts 0.0')
cardano_cli = cli.cardanoCliStr()

if arguments["--num-accounts"]:
  num_accounts = int(arguments["--num-accounts"])
else:
  print("Must specify number of accounts")
  exit(1)

if arguments["--delegation-amount"]:
  delegation_amount = int(arguments["--delegation-amount"])
else:
  delegation_amount = 10000000000000

if arguments["--signing-key-file"] and os.path.exists(arguments["--signing-key-file"]):
  utxo_signing_key = Path(arguments["--signing-key-file"])
else:
  print("Must specify signing key file")
  exit(1)

if arguments["--testnet-magic"]:
  network_args = ["--testnet-magic", arguments["--testnet-magic"]]
else:
  network_args = ["--mainnet"]

def initialize_root_key(mnemonic):
    cli_args = [
        "cardano-address",
        "key",
        "from-recovery-phrase",
        "Shelley",
    ]
    p = subprocess.run(cli_args, input=mnemonic, capture_output=True, text=True)
    if p.returncode != 0:
        print(p.stderr)
        raise Exception("Unknown error converting mnemonic to root key")
    return p.stdout.rstrip()

def derive_account_key(root_key, public=False):
  return derive_child_key(root_key, f"1852H/1815H/0H", public=public)

def derive_payment_address_cli_skey(payment_key_file_str):
  with tempfile.NamedTemporaryFile("w+") as payment_vkey:
    subprocess.run([
        cardano_cli, "key", "verification-key",
        "--signing-key-file", "/dev/stdin",
        "--verification-key-file", payment_vkey.name
    ], input=payment_key_file_str, text=True, check=True)
    cli_args = [
        cardano_cli,
        "address",
        "build",
        "--verification-key-file",
        payment_vkey.name,
        *network_args
    ]
    return subprocess.check_output(cli_args, text=True).rstrip()

def derive_stake_address(stake):
  cli_args = [
      "cardano-address",
      "address",
      "stake",
      "--network-tag",
      "testnet" if arguments["--testnet-magic"] else "mainnet"
  ]
  p = subprocess.run(cli_args, input=stake, capture_output=True, text=True)
  if p.returncode != 0:
      print(p.stderr)
      raise Exception(f"Unknown error deriving account key from root key")
  return p.stdout.rstrip()

def derive_delegation_address(payment_address, stake_vkey):
  cli_args = [
      "cardano-address",
      "address",
      "delegation",
      stake_vkey
  ]
  p = subprocess.run(cli_args, input=payment_address, capture_output=True, text=True)
  if p.returncode != 0:
      print(p.stderr)
      raise Exception(f"Unknown error deriving account key from root key")
  return p.stdout.rstrip()

def derive_child_key(key, derivation, public=False, chain_code=True):
  if chain_code:
    chain_code_arg = "--with-chain-code"
  else:
    chain_code_arg = "--without-chain-code"
  cli_args = [
      "cardano-address",
      "key",
      "child",
      derivation
  ]
  p = subprocess.run(cli_args, input=key, capture_output=True, text=True)
  if p.returncode != 0:
      print(p.stderr)
      raise Exception(f"Unknown error deriving account key from root key")
  skey = p.stdout.rstrip()
  if public:
    cli_args = [
        "cardano-address",
        "key",
        "public",
        chain_code_arg
    ]
    p = subprocess.run(cli_args, input=skey, capture_output=True, text=True)
    if p.returncode != 0:
        print(p.stderr)
        raise Exception(f"Unknown error retrieving public key")
    return p.stdout.rstrip()
  else:
    return skey

def derive_stake_skey(stake_xsk):
  cli_args = [
      cardano_cli,
      "key",
      "convert-cardano-address-key",
      "--shelley-stake-key",
      "--signing-key-file",
      "/dev/stdin",
      "--out-file",
      "/dev/stdout"
  ]
  p = subprocess.run(cli_args, input=stake_xsk, capture_output=True, text=True)
  if p.returncode != 0:
      print(p.stderr)
      raise Exception(f"Unknown error deriving stake skey")
  skey = p.stdout.rstrip()
  return skey

def generateStakeRegistration(stake_vkey, file, stake_deposit):
  cli_args = [
      cardano_cli,
      era,
      "stake-address",
      "registration-certificate",
      "--stake-verification-key",
      stake_vkey,
      "--key-reg-deposit-amt",
      str(stake_deposit),
      "--out-file",
      file.name
  ]
  p = subprocess.run(cli_args, input=None, capture_output=True, text=True)
  if p.returncode != 0:
      print(p.stderr)
      raise Exception(f"Unknown error generating registration certificate")
  return

def createTx(txin, stake_vkey, stake_skey, delegation_address, change_address, payment_signing_key_str, out_file, delegation_amount, stake_deposit):
  with tempfile.NamedTemporaryFile("w+") as stake_reg_cert, tempfile.NamedTemporaryFile("w+") as tx_body:
    generateStakeRegistration(stake_vkey, stake_reg_cert, stake_deposit)
    fee = 200000
    new_lovelace = txin[1] - stake_deposit - fee - delegation_amount
    cli_args = [
        cardano_cli,
        era,
        "transaction",
        "build-raw",
        "--out-file",
        tx_body.name,
        "--tx-in",
        txin[0],
        "--tx-out",
        f"{change_address}+{new_lovelace}",
        "--tx-out",
        f"{delegation_address}+{delegation_amount}",
        "--fee",
        str(fee),
        "--certificate-file",
        stake_reg_cert.name
    ]
    p = subprocess.run(cli_args, input=None, capture_output=True, text=True)
    if p.returncode != 0:
        print(p.stderr)
        print(f"died at tx file: {out_file}")
        raise Exception(f"Unknown error creating transaction")
    txid = signTx(tx_body, payment_signing_key_str, stake_skey, out_file)
    return (f"{txid}#0", new_lovelace)

def getLargestUtxoForAddress(address):
    utxo = json.loads(subprocess.check_output([
        cardano_cli, era, "query", "utxo", "--output-json", *network_args, "--address", address
    ]))
    if not utxo:
      print("address has no available utxos")
      exit(1)
    lovelace = 0
    txin = None
    for k,v in utxo.items():
      if(len(v['value']) == 1 and v['value']['lovelace'] > lovelace):
        lovelace =v['value']['lovelace']
        txin = (k,lovelace)
    if txin == None:
      print("No suitable utxo could be found")
      exit(1)
    return txin

def signTx(tx_body, utxo_signing_key_str, stake_skey_str, out_file):
  # Pass both signing keys through file descriptors, keeping them out of argv.
  with os.fdopen(os.memfd_create("stake-key"), "w+") as stake_key:
    stake_key.write(stake_skey_str)
    stake_key.seek(0)
    subprocess.run([
        cardano_cli, era, "transaction", "sign",
        "--tx-body-file", tx_body.name,
        "--signing-key-file", "/dev/stdin",
        "--signing-key-file", f"/dev/fd/{stake_key.fileno()}",
        "--out-file", out_file
    ], input=utxo_signing_key_str, text=True, pass_fds=(stake_key.fileno(),), check=True)
  cli_args = [cardano_cli, era, "transaction", "txid", "--tx-file", out_file, "--output-text"]
  p = subprocess.run(cli_args, input=None, capture_output=True, text=True)
  if p.returncode != 0:
      print(p.stderr)
      raise Exception(f"Unknown error retrieving txid")
  return p.stdout.rstrip()

def sendTx(out_file):
  cli_args = [cardano_cli, era, "transaction", "submit", "--tx-file", out_file, *network_args]
  p = subprocess.run(cli_args, input=None, capture_output=True, text=True)
  if p.returncode != 0:
      print(p.stderr)
      raise Exception(f"Unknown error sending transaction")

if arguments["--wallet-mnemonic"]:
  with open(arguments["--wallet-mnemonic"], 'r') as file:
    mnemonic = file.read().replace('\n', '')
  wallet_root_skey = initialize_root_key(mnemonic)
  wallet_account_skey = derive_account_key(wallet_root_skey, public=False)
else:
  print("Must specify wallet mnemonic")
  exit(1)

# Convert the signing key to a str so sops decryption and file redirection can be used for the file input arg
with open(utxo_signing_key, "r") as file:
  utxo_signing_key_str = file.read()
payment_addr = derive_payment_address_cli_skey(utxo_signing_key_str)
if not arguments["--print-only"]:
  # The CLI's latest era can lag the node after a hard fork.
  era = os.getenv("ERA_CMD")
  if not era:
    tip = json.loads(subprocess.check_output([cardano_cli, "query", "tip", *network_args]))
    era = (tip.get("era") or "").lower()
  if era not in ("latest", "conway", "dijkstra"):
    raise ValueError(f"Unsupported era {era!r}. Expected conway, dijkstra or latest.")
  stake_deposit = cli.getPParamsJson(*network_args, era=era)["stakeAddressDeposit"]
  txin = getLargestUtxoForAddress(payment_addr)

faucetStakeSql = ""
faucetDelegSql = ""
for i in range(0, num_accounts):
  stake_vkey_ext = derive_child_key(wallet_account_skey, f"2/{i}", public=True, chain_code=True)
  delegation_address = derive_delegation_address(payment_addr, stake_vkey_ext)
  if arguments["--print-only"]:
    stake_address = derive_stake_address(stake_vkey_ext)
    if i == 0:
      faucetStakeSql="CREATE TABLE IF NOT EXISTS faucet_stake_addr AS (SELECT * FROM json_each_text('{"
      faucetDelegSql="CREATE TABLE IF NOT EXISTS faucet_deleg_addr AS (SELECT * FROM json_each_text('{"

    faucetStakeSql+=f'"{i}":"{stake_address}",'
    faucetDelegSql+=f'"{i}":"{delegation_address}",'
  else:
    stake_vkey = derive_child_key(wallet_account_skey, f"2/{i}", public=True, chain_code=False)
    stake_xsk = derive_child_key(wallet_account_skey, f"2/{i}", public=False)
    stake_skey = derive_stake_skey(stake_xsk)
    out_file = f"tx-deleg-account-{i:03}.txsigned"
    txin = createTx(txin, stake_vkey, stake_skey, delegation_address, payment_addr, utxo_signing_key_str, out_file, delegation_amount, stake_deposit)
    print(f"Setting up delegation for {i:03} and submitting the transaction")
    sendTx(out_file)

if arguments["--print-only"]:
  faucetStakeSql = faucetStakeSql.rstrip(',') + "}'));"
  faucetDelegSql = faucetDelegSql.rstrip(',') + "}'));"
  print(faucetStakeSql)
  print(faucetDelegSql)
