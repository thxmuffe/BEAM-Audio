"""Use only native Python keyring backends, never a plaintext fallback."""
import sys


def main():
    if sys.platform == "win32":
        from keyring.backends.Windows import WinVaultKeyring as Vault
    else:
        from keyring.backends.SecretService import Keyring as Vault
    vault = Vault()
    operation, provider = sys.argv[1:]
    key = ("audio.beam.cli." + provider, "assistant")
    if operation == "get":
        value = vault.get_password(*key)
        if value is None:
            return 2
        sys.stdout.write(value)
    elif operation == "set":
        vault.set_password(*key, input())
    elif operation == "delete" and vault.get_password(*key) is not None:
        vault.delete_password(*key)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        sys.exit(1)
