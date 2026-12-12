#include <dirent.h>
#include <stdio.h>
int main(int argc, char **argv) {
  const char *p = argc > 1 ? argv[1] : "/";
  DIR *d = opendir(p);
  if (!d) { perror(p); return 1; }
  struct dirent *e;
  while ((e = readdir(d))) printf("%s\n", e->d_name);
  closedir(d);
  return 0;
}
