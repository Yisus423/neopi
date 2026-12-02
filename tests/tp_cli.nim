## Tests for ROADMAP #27: the CLI's space-separated option values.
import neopi
import unittest2

suite "the CLI's option values":
  test "--provider x (the space-separated form) is accepted":
    let parsed = parseArgs(@["--provider", "groq"])
    check parsed.provider == "groq"
    check parsed.sawProvider == true

  test "--provider=x (the attached form) still works":
    let parsed = parseArgs(@["--provider=groq"])
    check parsed.provider == "groq"
    check parsed.sawProvider == true

  test "--provider:x (the colon form) still works":
    let parsed = parseArgs(@["--provider:groq"])
    check parsed.provider == "groq"
    check parsed.sawProvider == true

  test "--model x and --model=x are both accepted":
    let a = parseArgs(@["--model", "m1"])
    check a.model == "m1"
    let b = parseArgs(@["--model=m1"])
    check b.model == "m1"

  test "--base-url x and --base-url=x are both accepted":
    let a = parseArgs(@["--base-url", "http://localhost:8080"])
    check a.baseUrl == "http://localhost:8080"
    let b = parseArgs(@["--base-url=http://localhost:8080"])
    check b.baseUrl == "http://localhost:8080"

  test "a second positional argument is still an error":
    expect ValueError:
      discard parseArgs(@["one", "two"])

  test "an unknown option is an error":
    expect ValueError:
      discard parseArgs(@["--nope"])
