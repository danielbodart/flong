#include <stdio.h>
int main(int c, char **v){ FILE *f=fopen(c>1?v[1]:"/mnt/from-guest.txt","w"); if(!f){perror("fopen");return 1;} fprintf(f,"written by unikraft guest\n"); fclose(f); puts("wrote"); return 0; }
