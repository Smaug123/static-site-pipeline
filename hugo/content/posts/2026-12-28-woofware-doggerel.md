---
lastmod: "2026-12-28T15:00:00.0000000+00:00"
author: patrick
categories:
- programming
date: "2026-12-28T15:00:00.0000000+00:00"
title: "Announcing WoofWare.Doggerel, a source generator for F#"
summary: "WoofWare.Doggerel is an F# source generator written in Rust. It is very fast, sandboxed, and has stable versioning."
---

I've just released [WoofWare.Doggerel](https://github.com/WoofWare/borzoi/tree/d6566c2d401e52a6c3faf5baf0549878308e92f6/crates/generator), which is a bit like [Myriad](https://github.com/MoiraeSoftware/myriad) but fixing my various gripes with it.
See [the example plugins](https://github.com/WoofWare/WoofWare.Doggerel.Plugins/).

The big headline is that it's very, very fast.

## Output example

This example was ported from [WoofWare.Myriad.Plugins](https://github.com/Smaug123/WoofWare.Myriad.Plugins), which is why the `JsonParse` attribute is there.
A more idiomatic generator would probably use the toml file to configure this instead, and wouldn't use an attribute at all.

Here's an input to which the `json_parse` generator is applied.
That particular generator creates a reflection-free function `R.jsonParse : Json.Nodes.JsonNode -> R`.

```fsharp
namespace Example

[<WoofWare.Myriad.Plugins.JsonParse>]
type R = { A : int ; B : string option}
```

The output is quite hard to read, because the code printer is very simple (it doesn't work very hard to e.g. trim excess brackets):

```fsharp
namespace Example
[<RequireQualifiedAccess; CompilationRepresentation(CompilationRepresentationFlags.ModuleSuffix)>]
module R =
  let jsonParse ((node) : (System.Text.Json.Nodes.JsonNode)) = ((let arg_1 = (match (((node).[("b")]) |> (Option.ofObj)) with | (None) -> (None) | (Some (v)) -> (((v.AsValue ()).GetValue<(System.String)> ()) |> (Some))) in let arg_0 = (match (((node).[("a")]) |> (Option.ofObj)) with | (None) -> (raise (System.Collections.Generic.KeyNotFoundException (sprintf ("Required key '%s' not found on JSON object") ("a")))) | (Some (node)) -> ((node.AsValue ()).GetValue<(System.Int32)> ())) in ({ A = (arg_0); B = (arg_1) })) : (R))
```

Running it through Fantomas to make this a bit less weird:

```fsharp
namespace Example

[<RequireQualifiedAccess; CompilationRepresentation(CompilationRepresentationFlags.ModuleSuffix)>]
module R =
    let jsonParse ((node): (System.Text.Json.Nodes.JsonNode)) =
        ((let arg_1 =
            (match (((node).[("b")]) |> (Option.ofObj)) with
             | (None) -> (None)
             | (Some(v)) -> (((v.AsValue()).GetValue<(System.String)>()) |> (Some))) in

          let arg_0 =
              (match (((node).[("a")]) |> (Option.ofObj)) with
               | (None) ->
                   (raise (
                       System.Collections.Generic.KeyNotFoundException(
                           sprintf ("Required key '%s' not found on JSON object") ("a")
                       )
                   ))
               | (Some(node)) -> ((node.AsValue()).GetValue<(System.Int32)>())) in

          ({ A = (arg_0); B = (arg_1) }))
        : (R))
```

Moreover, though you can't see it here, this particular plugin reads F# 11 and outputs F# 4.6: the generator is explicit about what language versions it handles.
There was no way to even compile that generator in a way that *accidentally* outputs the F# 8 `_.Length` shorthand syntax: it's enforced in the types that you can only emit language features present in the targeted language version.

## Myriad's design restrictions

Myriad is pretty great, but it's built on .NET and [the F# Compiler Service](https://github.com/dotnet/fsharp) and [Fantomas](https://github.com/fsprojects/fantomas), which mean there's a number of hard restrictions on how good it can be:

* It's really slow. The .NET runtime is super slow, which means Fantomas is slow. FCS is slow because it's old and also it's more .NET code.
* It doesn't operate on a versioned syntax tree, because FCS doesn't offer one. This means you're locked into whatever F# language version is supported at the version of FCS which Myriad makes available to you.
* It's impure: a source generator is just arbitrary .NET code.

Also a restriction which I don't actually mind:

* It's .NET-only: you have to write in a .NET language, almost certainly F#.

## Lifting the design restrictions

In the course of writing [my F# LSP](https://github.com/WoofWare/borzoi), I decided to fix these problems by design.

* It's in Rust, not .NET code, so it simply doesn't have the startup time of the .NET runtime.
* Its syntax tree is not literally a tree structure in memory dancing around the heap, so it's much faster.

### Purity through WASM

The boundary between plugin author code and the execution engine is WASM with a defined contract, so you can freely upgrade the execution engine or the plugins independently (as far as this is logically possible).

The WASM automatically provides sandboxing and enforces to some extent that your plugin provides a pure function of its inputs, so the plugin code is tightly constrained in what it can do and what external state it can access (although the generated F# is of course a free-for-all after the build, and the NuGet package which *supplies* the plugin can do whatever it likes in its MsBuild targets).

I only intend supplying Rust and F# SDKs, but as long as you can produce a WASM module obeying the right contract, you can write a generator in any language.

### AST versioning

There's one internal F# syntax tree, and each F# language version is projected from that tree.
You write tooling (analysers, formatters) against a specific named F# language version; that tree is stable even when the F# language changes in the future.

If your generator tries to consume source code which contains *newer* syntax than it supports, in general it'll receive an "Unknown" AST node in the bad code positions.

It's intended that the wire format is fully forward compatible, so that you can upgrade the generator and the plugins all independently of each other, although right now that's not quite true because the AST isn't quite stable yet.
It will become true, though.

## Results

Did I mention it's really fast?
The execution time is about 1/75th of Myriad's, on a fairly representative set of examples, essentially removing the overhead of source generation entirely.

It also has the benefit that the author of a generator gets to stick with a particular supported language version and doesn't have to change the generator when Doggerel does.

## Non-goals

Readability.
We use a [very basic reference printer](https://github.com/WoofWare/borzoi/tree/d6566c2d401e52a6c3faf5baf0549878308e92f6/crates/print).
The output of this printer is extremely verbose: it's designed only to be unambiguous and fast.

For example, here's a snippet of output:

```fsharp
// normal person
let x = fun () ((), x) () -> x
// borzoi-print
let x = fun () ((()), (x)) () -> (x)
```

## How to use

### Writing a generator

As of this writing, we only supply a Rust authoring SDK, although the protocol is language-independent.

TODO: write a generator and package it to NuGet

### Consuming a generator

If you're trying to generate files in the `Foo.fsproj` project, create `Foo.fsproj.doggerel.toml` as follows:

TODO: the wasm module needs to have been materialised out of the NuGet package somehow

TODO: what about generating into the obj/ folder if you don't want to commit it?

```toml
version = 1
# All generated outputs get placed in this folder
directory = "Generated"

# A list of the generators you want to run, and on which files.
# The first entry: output `Generated/Json.fs` by running
# the `json_parse` generator on the input file `../plugin/JsonRecord.fs`.
[[output]]
file = "Json.fs"
generator = "json_parse.wasm"

[output.inputs]
source = "../plugin/JsonRecord.fs"

# The second entry, the json_parse generator outputting
# `Generated/PureGymDto.fs`.
[[output]]
file = "PureGymDto.fs"
generator = "json_parse.wasm"

[output.inputs]
source = "../plugin/PureGymDto.fs"

# Third entry
[[output]]
file = "Vault.fs"
generator = "json_parse.wasm"

[output.inputs]
source = "../plugin/Vault.fs"

# Fourth entry
[[output]]
file = "Serde.fs"
generator = "json_parse.wasm"

[output.inputs]
source = "../plugin/SerializationAndDeserialization.fs"
```

Take a package reference on the specific generators you want to be made available, and on WoofWare.Doggerel.

```xml
<Project Sdk="Microsoft.NET.Sdk">
  <!-- All your usual stuff -->
  <PropertyGroup>
    <TargetFramework>net10.0</TargetFramework>
    <IsPackable>false</IsPackable>
    <OtherFlags>--reflectionfree $(OtherFlags)</OtherFlags>
    <Nullable>enable</Nullable>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
  </PropertyGroup>

  <ItemGroup>
    <!--
    An existing file.
    json_parse takes an existing source file and generates some helper modules based on it; this is the existing file.
    In general, a source generator doesn't have to be of this shape; it could even take no inputs at all.
    -->
    <Compile Include="../plugin/JsonRecord.fs" />
    <!-- This is a generated file, not in the source checkout: -->
    <Compile Include="Generated/Json.fs" />
    <!-- The other examples: -->
    <Compile Include="../plugin/PureGymDto.fs" />
    <Compile Include="Generated/PureGymDto.fs" />
    <Compile Include="../plugin/Vault.fs" />
    <Compile Include="Generated/Vault.fs" />
    <Compile Include="../plugin/SerializationAndDeserialization.fs" />
    <Compile Include="Generated/Serde.fs" />
  </ItemGroup>

  <!-- The source generator and plugin -->
  <ItemGroup>
    <PackageReference Include="WoofWare.Doggerel"
                      Version="1.0.0" PrivateAssets="all" />
    <PackageReference Include="WoofWare.Doggerel.Plugins.JsonParse"
                      Version="1.0.0" PrivateAssets="all" />
  </ItemGroup>
</Project>
```

The above runs the generator during the build, as Myriad does.

You can also run `doggerel --check` or `dotnet build -t:DoggerelCheck` to determine whether generated files are up to date: personally I prefer to commit the generated files, in which case you probably want to put that in your pipeline.

## Interesting facts about the WASM interface

The whole thing is built around an API of this shape:

```
step(parameters, answers-so-far) -> request-for-information | completed-file-AST | refusal
```

Your plugin supplies that pure `step` function, and you keep on asking the generator infrastructure for the information you need (essentially moving state from the outside world into the sandbox on demand), until you have enough information to generate the file.

The result is that the generation is:
* deterministic and replayable
* dependency-tracked and compositional: the topological sorting of chains of generation happens for you, so that Doggerel ensures each dependency is up to date before the next generator runs. Diamond dependencies Just Work (minimal and complete), cycles are statically rejected, and stale intermediate files are always correctly regenerated
* completely independent of MSBuild (it can be driven by a standalone binary instead)

## Correctness

A *lot* of work has gone into this.
We perform a lot of differential testing of the parser against FCS.
We also generate many random syntax trees and check that they round-trip, and we use WoofWare.Myriad.Plugins's own acceptance tests.

Here's an example of something we found through randomised testing: these are different, so you can't just shove parens around everything!

```fsharp
let f () = 1
let g (()) = 1
```

These have signatures as follows:

```
Int32 f()
Int32 g(Microsoft.FSharp.Core.Unit)
```

## Things to know if you're considering migrating from Myriad

* You currently only get a syntax tree. I'm going to expand it to generalised access to the bytes of an input file.
* You'll need to port your plugin to Rust, at the moment.
* Doggerel requires a single directory to contain the generated sources; Myriad lets you place the generated files in arbitrary places. (We will soon be able to keep them out of the source tree entirely, by putting them in `obj/`; see [the open issue](https://github.com/WoofWare/borzoi/issues/2298).)
* We only ship for linux-arm64, linux-x64, and osx-arm64.

## Further work

This is the first and least component of the Woof Cinematic Universe of F# development.
Subsequent work, which has been in flight for months but is not yet ready:

* An analyzer framework which is not limited by the speed of the F# compiler, and which has the same "you write against a stable wire protocol" property as Doggerel.
* After the analyzer framework is complete, Doggerel will gain access to that type information as well, so your generators can compute based on types.
* A [fast .NET SDK](https://github.com/WoofWare/WoofWare.Dotnet.Sdk), dramatically faster than Microsoft.NET.Sdk, interoperable with the original except when the original relies on the most cursed features of MSBuild. (This is *extremely* unfinished.)
* An [F# LSP](https://github.com/WoofWare/borzoi/tree/d6566c2d401e52a6c3faf5baf0549878308e92f6/crates/lsp) which is actually fast, and ideally which copes fully with interleaving C# and F# project references. This LSP will have first-class support for Doggerel-generated files.

Not currently planned but would be an obvious corollary:

* A source formatter which is much smarter than the existing [faithful but ugly one](https://github.com/WoofWare/borzoi/tree/d6566c2d401e52a6c3faf5baf0549878308e92f6/crates/print) which backs Doggerel. (Doggerel's reference printer takes about 1/10th the time Fantomas does.)

Not currently planned but I would very much like it:

* A replacement for NuGet that is actually fast.
* An MSIL interpreter in Rust, essentially a port of [WoofWare.PawPrint](https://github.com/WoofWare/WoofWare.PawPrint).
