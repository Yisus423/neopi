## Tests for ROADMAP #27: the CLI's space-separated option values.
import std/[os, strutils]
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
    expect CliParseError:
      discard parseArgs(@["one", "two"])

  test "an unknown option is an error":
    expect CliParseError:
      discard parseArgs(@["--nope"])

  test "a name that only PREFIXES an option is an error, not accepted":
    expect CliParseError:
      discard parseArgs(@["--providerfoo=groq"])

  test "the missing value of an option is an error":
    expect CliParseError:
      discard parseArgs(@["--provider"])

  test "the prompt is parsed, and options mix in either form":
    let parsed = parseArgs(@["hola", "--provider", "groq", "--model=m2"])
    check parsed.prompt == "hola"
    check parsed.provider == "groq"
    check parsed.model == "m2"

  test "--help is parsed as a flag, not an exit":
    let parsed = parseArgs(@["--help"])
    check parsed.wantsHelp == true
    check parsed.prompt == ""

  test "-v and --version are the same flag, and it does not ask for a prompt":
    for args in [@["-v"], @["--version"]]:
      let parsed = parseArgs(args)
      check parsed.wantsVersion == true
      check parsed.prompt == ""
      check parsed.wantsHelp == false

  test "the reported version is the one the package declares":
    # The version lives in neopi.nimble, and the binary reports it: a release
    # whose --version disagrees with its own package manifest is the kind of
    # drift the tag/artifact mismatch already cost once. This test reads the
    # manifest, so a bump that forgets the module fails here.
    let manifest = readFile("neopi.nimble")
    var declared = ""
    for line in manifest.splitLines():
      let s = line.strip()
      if s.startsWith("version") and '=' in s and '"' in s:
        declared = s.split('"')[1]
        break
    check declared.len > 0
    check Version == declared

suite "the CLI surface the extension flags ride on (ROADMAP #39 T4)":
  # registerFlag/getFlag consume the argv AFTER parseArgs, so the parser's
  # own semantics must not move to make room for them: these pin the exact
  # behavior the T4 slice promised not to touch.
  test "an unknown --option is still an error, not a captured flag":
    expect CliParseError:
      discard parseArgs(@["--extflag"])

  test "the built-in options still parse in both forms alongside the prompt":
    let parsed = parseArgs(@["--provider=groq", "--model", "m9", "the prompt"])
    check parsed.provider == "groq"
    check parsed.sawProvider == true
    check parsed.model == "m9"
    check parsed.prompt == "the prompt"
    check parsed.wantsHelp == false
    check parsed.wantsVersion == false
