package main

import "flag"

func main() {
	host := flag.String("host", "", "MacBook IP manzili (ixtiyoriy, masalan: 192.168.1.15)")
	flag.Parse()
	runApp(*host)
}
