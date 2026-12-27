/// Names that break naive URL handling (spec `webdav-remote`, WD14.3).
const List<String> awkward = <String>[
  'with space',
  'a#b',
  'a?b',
  '100%',
  '%41',
  'a+b',
  'a&b',
  'a;b=c',
  "it's (ok)!*",
  'café',
  '日本語',
  'save 😀.sav',
  '.hidden',
  'trail.',
  '~tilde',
];
