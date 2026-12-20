def assign_name: .Name.Value;
def static_word($vars):
  def part:
    if .Type == "Lit" or .Type == "SglQuoted" then .Value
    elif .Type == "DblQuoted" then [.Parts[] | part] | if any(.[]; . == null) then null else join("") end
    elif .Type == "ParamExp" and ((keys - ["Type","Pos","End","Dollar","Rbrace","Short","Param"]) == [])
    then $vars[.Param.Value]
    else null end;
  [.Parts[]? | part] | if any(.[]; . == null) then null else join("") end;

def pr_options:
  reduce .[] as $word ({skip: false, pending: null, target: {}, draft: false, dry_run: false};
    if .skip then .skip = false
    elif .pending then .target[.pending] = $word | .pending = null
    elif $word == "--repo" or $word == "-R" then .pending = "repo"
    elif $word == "--head" or $word == "-H" then .pending = "head"
    elif ($word // "" | startswith("--repo=")) then .target.repo = ($word | ltrimstr("--repo="))
    elif ($word // "" | startswith("--head=")) then .target.head = ($word | ltrimstr("--head="))
    elif $word == "--draft" or $word == "-d" or $word == "--draft=true" then .draft = true
    elif $word == "--draft=false" then .draft = false
    elif $word == "--dry-run" or $word == "--dry-run=true" then .dry_run = true
    elif $word == "--dry-run=false" then .dry_run = false
    elif ["--assignee","-a","--base","-B","--body","-b","--body-file","-F","--label","-l",
          "--milestone","-m","--project","-p","--reviewer","-r","--template","-T","--title","-t"]
      | index($word) != null then .skip = true
    else . end);

. as $file
| [$file | .. | objects | .Assigns[]? | assign_name] as $assigned
| any($file | .. | objects | select(.Type == "CallExpr" and .Args);
    . as $call
    | (reduce ($file.Stmts[].Cmd | select(.Type == "CallExpr" and (.Args | not))
        | .Assigns[]? | select(.Pos.Offset < $call.Pos.Offset)) as $assignment
        ({}; ($assignment | assign_name) as $name
          | if [$assigned[] | select(. == $name)] | length == 1
            then .[$name] = ($assignment.Value | static_word({}))
            else . end)) as $vars
    | [$call.Args[] | static_word($vars)]
    | if .[0:2] == ["rtk", "proxy"] then .[2:]
      elif .[0] == "rtk" then .[1:] else . end
    | .[0:3] == ["gh", "pr", "create"] and (
        (.[3:] | pr_options) as $options
        | $options.draft
          and ($options.dry_run | not)
          and ($options.target.repo // "" | ascii_downcase | test("^(github\\.com/)?devantler-tech/[a-z0-9_.-]+$"))
          and ($options.target.head // "" | test("^([^:]+:)?(refs/heads/)?codex/[^[:space:]]+$"))
          and (any($call.Assigns[]?;
            assign_name == "CODEX_DRAFT_ADMISSION_EXCEPTION"
            and (.Value | static_word({}) | . == "hotfix" or . == "parked-unblocker")) | not)))
