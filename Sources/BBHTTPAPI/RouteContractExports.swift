//  RouteContractExports
//  The rule vocabulary `ValidationRules` answers in, re-exported with it.
//
//  `ValidationRules.ruleSet(for:)` hands back these types, and every reader of the rule table
//  (the validation stage, the parity suite, the document) reads them through it. They are
//  declared in BBRouteContract, beside the fields whose rules they are, and re-exported here
//  so that naming the table's answer needs no second import. Only these four: the rest of the
//  contract is imported where it is used.

@_exported import struct BBRouteContract.FieldValidation
@_exported import enum BBRouteContract.ValidationRule
@_exported import struct BBRouteContract.ValidationRuleSet
@_exported import enum BBRouteContract.ValidationSource
