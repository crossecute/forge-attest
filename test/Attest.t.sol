// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm, SafeTxLib} from "./SafeTx.sol";

/// @title AttestTest
/// @notice Independent (Solidity) recomputation of the Safe transaction hash for
///         the JSON a producer actually emitted. `forge-attest`'s bash side normalises
///         the same JSON with `lib/normalize.sh` and hashes it with `cast`; this
///         test proves the two agree and both match the pinned expectation, so
///         no single implementation is trusted.
///
///         Deliberately reads the *raw* producer output rather than the bash
///         side's canonical form: consuming the normalised JSON would make the
///         cross-check blind to a bug in normalisation itself, which is where the
///         interesting work (reading batches, MultiSend packing) happens.
///
///         Inputs come from env (set by attest.sh):
///           ATTEST_JSON                    path to the producer's JSON, under ./out
///           ATTEST_OUT                     where to write the hashes, under ./out (optional; "" = out)
///           ATTEST_INPUT_FORMAT            explicit reader, or auto
///           ATTEST_INPUT_PROFILE           named producer/encoding profile
///           ATTEST_EXPECTED_SAFE_TX_HASH   the hash to assert against
///           ATTEST_SAFE                    Safe address       (batch and call formats)
///           ATTEST_NONCE                   Safe nonce         (batch and call formats)
///           ATTEST_CHAIN_ID                chain id           (optional; "" = from JSON)
///           ATTEST_SAFE_VERSION            Safe version       (optional; "" = 1.3.0)
///           ATTEST_MULTISEND               MultiSend override (optional)
///           ATTEST_FORCE_MULTISEND         "1" to wrap a single-transaction batch
///           ATTEST_CHILD_SAFE              child Safe approving on the parent (optional)
///           ATTEST_CHILD_NONCE             that child's nonce
///           ATTEST_CHILD_APPROVAL          "" or plain, or preimage-suffix (optional)
contract AttestTest {
    using SafeTxLib for SafeTxLib.SafeTx;

    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function test_SafeTxHashMatchesExpected() external {
        // This is a driver for attest.sh, not a self-contained unit test: with no
        // claim in the environment there is nothing to check, so a bare
        // `forge test` skips it. The unit coverage lives in SafeTxHash.t.sol.
        string memory path = vm.envOr("ATTEST_JSON", string(""));
        if (bytes(path).length == 0) return;

        string memory json = vm.readFile(path);
        bytes32 expected = vm.parseBytes32(vm.envString("ATTEST_EXPECTED_SAFE_TX_HASH"));

        SafeTxLib.Binding memory b;
        b.safe = _envAddress("ATTEST_SAFE");
        b.nonce = _envUint("ATTEST_NONCE");
        b.chainId = _envUint("ATTEST_CHAIN_ID");
        b.safeVersion = vm.envOr("ATTEST_SAFE_VERSION", string(""));
        b.multiSend = _envAddress("ATTEST_MULTISEND");
        b.forceMultiSend = keccak256(bytes(vm.envOr("ATTEST_FORCE_MULTISEND", string("")))) == keccak256("1");
        // Batch and call formats carry no gas/refund fields, so they come from the same
        // config the bash side reads. Omitting them here would make a non-zero
        // config diverge between the two derivations.
        b.safeTxGas = _envUint("ATTEST_SAFE_TX_GAS");
        b.baseGas = _envUint("ATTEST_BASE_GAS");
        b.gasPrice = _envUint("ATTEST_GAS_PRICE");
        b.gasToken = _envAddress("ATTEST_GAS_TOKEN");
        b.refundReceiver = _envAddress("ATTEST_REFUND_RECEIVER");

        SafeTxLib.SafeTx memory t = SafeTxLib.readWithFormat(
            json, b, vm.envOr("ATTEST_INPUT_FORMAT", string("")), vm.envOr("ATTEST_INPUT_PROFILE", string(""))
        );
        _assertClaimBindings(t);
        bytes32 computed = t.hash();
        if (b.safe == address(0)) b.safe = t.safe;

        // Publish the computed hash so the orchestrator can display and compare it.
        vm.writeFile(_outFile("solidity-safe-tx-hash.txt"), vm.toString(computed));

        // A nested claim: the child Safe approves `computed` on the parent. The
        // approval is constructed here independently of the bash side rather than
        // read back from it, so the two remain a check on each other.
        address child = _envAddress("ATTEST_CHILD_SAFE");
        if (child != address(0)) {
            string memory profile = vm.envOr("ATTEST_CHILD_APPROVAL", string(""));
            uint256 childNonce = _requiredEnvUint("ATTEST_CHILD_NONCE");
            SafeTxLib.SafeTx memory approval;
            if (keccak256(bytes(profile)) == keccak256("preimage-suffix")) {
                approval = SafeTxLib.approvalTxWithPreimage(t, computed, child, childNonce, b.safeVersion);
            } else {
                require(bytes(profile).length == 0 || keccak256(bytes(profile)) == keccak256("plain"), "unknown child_approval");
                approval = SafeTxLib.approvalTx(b.safe, computed, child, childNonce, t.chainId, b.safeVersion);
            }
            vm.writeFile(_outFile("solidity-child-safe-tx-hash.txt"), vm.toString(approval.hash()));
        }

        require(
            computed == expected,
            string.concat(
                "solidity-derived Safe tx hash ", vm.toString(computed), " != expected ", vm.toString(expected)
            )
        );
    }

    function _outFile(string memory name) private view returns (string memory) {
        return string.concat(vm.envOr("ATTEST_OUT", string("out")), "/", name);
    }

    function _assertClaimBindings(SafeTxLib.SafeTx memory t) private view {
        _assertUint("ATTEST_NONCE", t.nonce);
        _assertUint("ATTEST_CHAIN_ID", t.chainId);
        _assertUint("ATTEST_SAFE_TX_GAS", t.safeTxGas);
        _assertUint("ATTEST_BASE_GAS", t.baseGas);
        _assertUint("ATTEST_GAS_PRICE", t.gasPrice);
        _assertAddress("ATTEST_SAFE", t.safe);
        _assertAddress("ATTEST_GAS_TOKEN", t.gasToken);
        _assertAddress("ATTEST_REFUND_RECEIVER", t.refundReceiver);
    }

    function _assertUint(string memory name, uint256 actual) private view {
        string memory given = vm.envOr(name, string(""));
        require(bytes(given).length == 0 || vm.parseUint(given) == actual, string.concat(name, " mismatch"));
    }

    function _assertAddress(string memory name, address actual) private view {
        string memory given = vm.envOr(name, string(""));
        require(bytes(given).length == 0 || vm.parseAddress(given) == actual, string.concat(name, " mismatch"));
    }

    function _envUint(string memory name) private view returns (uint256) {
        string memory v = vm.envOr(name, string(""));
        return bytes(v).length == 0 ? 0 : vm.parseUint(v);
    }

    /// @dev 0 is a legitimate nonce, so an absent one cannot be defaulted. The
    ///      result would be a valid-looking hash for a transaction nobody meant.
    ///      attest.sh treats it as required too.
    function _requiredEnvUint(string memory name) private view returns (uint256) {
        string memory v = vm.envOr(name, string(""));
        require(bytes(v).length != 0, string.concat(name, " is required when ATTEST_CHILD_SAFE is set"));
        return vm.parseUint(v);
    }

    function _envAddress(string memory name) private view returns (address) {
        string memory v = vm.envOr(name, string(""));
        return bytes(v).length == 0 ? address(0) : vm.parseAddress(v);
    }
}
